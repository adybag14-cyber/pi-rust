//! Native session facade. No environment lookups, prompt discovery, extension
//! loading or implicit tool permissions. The caller always supplies the client.
const std = @import("std");
const agent = @import("agent/root.zig");
const ai = @import("ai/root.zig");
const usage_evidence = @import("agent/usage_evidence.zig");
const resources = @import("coding_agent/resources.zig");
const prompt_builder = @import("coding_agent/system_prompt.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Read-only accounting of an explicit native or Pi JSONL file. No client,
/// prompt, tool, file mutation or persistent session required.
pub const fileUsage = agent.session.fileUsage;
pub const fileUsageByModel = agent.session.fileUsageByModel;
pub const fileUsageAt = agent.session.fileUsageAt;
pub const fileUsageByModelAt = agent.session.fileUsageByModelAt;
/// Pure, bounded equivalents for callers with no filesystem access.
/// Null selects the whole archive; a non-null ID selects its ancestry.
pub const jsonlUsage = agent.session.jsonlUsage;
pub const jsonlUsageByModel = agent.session.jsonlUsageByModel;
/// Numeric observation over caller-owned JSONL. The scope is mandatory.
/// Independent Pi is a caller declaration, never inferred or authenticated.
pub const ArchiveUsageOptions = @import("agent/accounting.zig").ArchiveUsageOptions;
pub const ArchiveUsageScope = @import("agent/accounting.zig").ArchiveUsageScope;
pub const ArchiveUsageEvidence = @import("agent/accounting.zig").ArchiveUsageEvidence;
pub const inspectArchiveUsageEvidence = agent.session.inspectArchiveUsageEvidence;
pub const HeaderSnapshot = agent.session.HeaderSnapshot;
pub const inspectJsonlHeader = agent.session.inspectJsonlHeader;
pub const jsonlBranches = agent.session.jsonlBranches;
pub const BranchList = agent.session.BranchList;
pub const SessionTree = agent.session.SessionTree;
pub const TreeEntry = agent.session.TreeEntry;
pub const jsonlTree = agent.session.jsonlTree;
pub const ArchiveEntryStructure = agent.session.ArchiveEntryStructure;
/// Read only one raw ancestry from caller-supplied native or Pi JSONL.
/// No contents or payloads are returned. Call deinit on a present result.
pub const inspectJsonlEntryStructure = agent.session.inspectJsonlEntryStructure;
pub const ModelStats = @import("agent/accounting.zig").Models;
pub const UsageEvidenceSource = usage_evidence.Source;
pub const UsageEvidenceReading = usage_evidence.Reading;
pub const UsageEvidenceMetric = usage_evidence.Metric;
pub const SessionUsageEvidence = usage_evidence.Recorded;
pub const UsageBranchAnchor = agent.session.Session.UsageBranchAnchor;
pub const OriginalUsageEvidence = agent.session.Session.OriginalUsageEvidence;
pub const OriginalUsageReceiptKind = agent.session.Session.OriginalUsageReceiptKind;
pub const OriginalUsageReconciliation = agent.session.Session.OriginalUsageReconciliation;

pub const ContextUsageEvidence = struct {
    observed_anchor: UsageEvidenceReading = .{},
    planning_estimate: UsageEvidenceReading = .{},
    context_window: ?usize = null,
    awaiting_fresh_usage: bool = false,
};

/// Project already-established context numbers; the caller supplies the result
/// of contextUsage explicitly. This never reads a session, reconstructs text,
/// or promotes local planning to a measurement, even with an observed anchor.
pub fn projectContextUsageEvidence(value: ?agent.budget.Usage) ContextUsageEvidence {
    const sample = value orelse return .{};
    const credible_anchor = if (sample.method == .usage_plus_tail and !sample.awaitingFreshUsage and
        (sample.lastUsageTokens orelse 0) != 0)
        sample.lastUsageTokens
    else
        null;
    return .{
        .observed_anchor = if (credible_anchor) |tokens| .{ .source = .observed, .tokens = tokens } else .{},
        .planning_estimate = .{ .source = .estimated, .tokens = sample.tokens },
        .context_window = if ((sample.contextWindow orelse 0) > 0) sample.contextWindow else null,
        .awaiting_fresh_usage = sample.awaitingFreshUsage,
    };
}

pub const FirstPromptCompactionForecast = agent.loop.FirstPromptCompactionForecast;

pub const Transcript = agent.transcript.Snapshot;
pub const SearchOptions = agent.discovery.Options;
pub const Edit = @import("agent/files.zig").Edit;
pub const EditOptions = @import("agent/files.zig").EditOptions;
pub const EditPreview = @import("agent/files.zig").EditPreview;
pub const previewEdits = @import("agent/files.zig").previewEdits;
pub const ReadOptions = @import("agent/read_window.zig").Options;
pub const ReadPage = @import("agent/read_window.zig").Result;
pub const ReadTruncation = @import("agent/read_window.zig").Truncation;
pub const previewRead = @import("agent/read_window.zig").preview;
pub const SearchResults = agent.discovery.Results;
pub const SearchDetails = @import("agent/search.zig").Details;

/// Inert inventory of explicitly supplied MCP JSON; never activates tools.
const mcp_config = @import("coding_agent/mcp.zig");
pub const McpConfigKind = mcp_config.ConfigKind;
pub const McpConfigScope = mcp_config.ConfigScope;
pub const McpConfigServer = mcp_config.ConfigServer;
pub const McpConfigSnapshot = mcp_config.ConfigSnapshot;
pub const inspectMcpConfig = mcp_config.inspectConfig;

/// Review migration source layout and name conflicts; never emit runnable config.
pub const McpMigrationSource = mcp_config.MigrationSource;
pub const McpMigrationSnapshot = mcp_config.MigrationSnapshot;
pub const inspectMcpMigration = mcp_config.inspectMigration;

/// Counts-only SDK observation of a stateless, explicitly allowed local
/// MCP test service. It never executes a template, reads content or adds tools.
pub const McpResourceTemplateProbe = mcp_config.ResourceTemplateProbe;
pub const McpResourceTemplateSummary = mcp_config.ResourceTemplateSummary;
pub const summarizeMcpResourceTemplates = mcp_config.summarizeResourceTemplates;

/// Inert summary of one caller-supplied package.json. No path or registry.
const packages = @import("coding_agent/packages.zig");
pub const PackageManifestSummary = packages.ManifestSummary;
pub const PackageResourceDeclarations = packages.ResourceDeclarations;
pub const inspectPackageManifest = packages.inspectManifest;

/// Lexical compatibility counts only; no installed resource discovery.
pub const PackageSelectorReview = packages.SelectorReview;
pub const inspectPackageSelectors = packages.inspectSelectors;

/// Pure caller-supplied metadata. Hit indices reference the original
/// input, not the active session or a configured provider.
pub const ModelSearchItem = @import("tui/model_search.zig").Item;
pub const ModelSearchStyle = @import("tui/model_search.zig").Style;
pub const ModelSearchHit = @import("tui/model_search.zig").Hit;
pub const searchModels = @import("tui/model_search.zig").search;
pub const distinctModelName = @import("tui/model_search.zig").distinctName;

pub const ModelReferenceRequest = @import("coding_agent/model_reference.zig").Request;
pub const ModelResolution = @import("coding_agent/model_reference.zig").Resolution;
pub const resolveModelReference = @import("coding_agent/model_reference.zig").resolve;

pub const ReadTool = enum { read, grep, find, ls };
pub const ToolSet = std.enums.EnumSet(ReadTool);
pub const ReadPolicy = agent.tools.ReadPolicy;
pub const ReadPolicyDecision = agent.tools.ReadPolicyDecision;

/// Optional context-accounting hints for a caller-supplied model. They
/// never enable automatic compaction or change the model's context window.
pub const ModelContextBudget = struct {
    reserve_tokens: ?usize = null,
    keep_recent_tokens: ?usize = null,

    fn valid(self: ModelContextBudget) bool {
        if (self.reserve_tokens) |reserve| if (reserve > 1_000_000_000) return false;
        if (self.keep_recent_tokens) |keep| if (keep == 0 or keep > 1_000_000_000) return false;
        return true;
    }

    fn apply(self: ModelContextBudget, base: agent.budget.Policy, model_window: ?usize) agent.budget.Policy {
        var policy = base;
        policy.model_window = model_window;
        if (self.reserve_tokens) |reserve| policy.reserve_tokens = reserve;
        if (self.keep_recent_tokens) |keep| policy.keep_recent_tokens = keep;
        return policy;
    }
};

pub const ThinkingLevel = enum { off, minimal, low, medium, high, xhigh, max };

pub const ImageOutputRate = ai.pricing.ImageOutputRate;
pub const ImageOutputSplit = ai.pricing.ImageOutputSplit;

/// Injected client, not a provider lookup. Keep the client alive until
/// replacement or deinit. All metadata and cost tiers are copied on success.
pub const Model = struct {
    client: ai.ModelClient,
    provider: []const u8,
    model: []const u8,
    api: []const u8,
    cost: ?ai.pricing.Rates = null,
    image_output_rate: ?ImageOutputRate = null,
    model_window: ?usize = null,
    context_budget: ModelContextBudget = .{},
    supports_images: bool = false,
    /// Optional prompt guidance to apply when selecting this model.
    /// Null preserves the session's current setting.
    thinking_level: ?[]const u8 = null,
    /// Optional ordered host declaration for local guidance only. Null is unknown.
    declared_thinking_levels: ?[]const ThinkingLevel = null,

    fn owned(self: Model, a: Allocator) !Model {
        for ([_][]const u8{ self.provider, self.api, self.model }) |field| {
            if (!agent.session.validLabel(field)) return error.InvalidModelIdentity;
        }
        if (self.model_window == 0) return error.InvalidContextWindow;
        if (!self.context_budget.valid()) return error.InvalidModelContextBudget;
        var copy = self;
        copy.provider = try a.dupe(u8, self.provider);
        copy.api = try a.dupe(u8, self.api);
        copy.model = try a.dupe(u8, self.model);
        if (self.thinking_level) |level| copy.thinking_level = try resources.thinkingLevel(level);
        if (self.declared_thinking_levels) |levels| {
            if (levels.len > std.meta.fields(ThinkingLevel).len) return error.TooManyDeclaredThinkingLevels;
            var seen = std.enums.EnumSet(ThinkingLevel).initEmpty();
            for (levels) |level| {
                if (seen.contains(level)) return error.DuplicateDeclaredThinkingLevel;
                seen.insert(level);
            }
            copy.declared_thinking_levels = try a.dupe(ThinkingLevel, levels);
        }
        copy.cost = if (try pricing(a, self.cost, self.image_output_rate)) |book| book.rates else null;
        return copy;
    }

    fn declaredThinkingDefault(self: Model) ?ThinkingLevel {
        const hint = self.thinking_level orelse return null;
        const levels = self.declared_thinking_levels orelse return null;
        const exact = std.meta.stringToEnum(ThinkingLevel, hint) orelse return null;
        for (levels) |level| {
            if (level == exact) return exact;
        }
        return null;
    }

    fn identity(self: Model) ModelIdentity {
        return .{ .provider = self.provider, .api = self.api, .model = self.model };
    }
};

pub const ModelIdentity = struct {
    provider: []const u8,
    model: []const u8,
    api: []const u8,

    fn eql(self: ModelIdentity, other: ModelIdentity) bool {
        return std.mem.eql(u8, self.provider, other.provider) and
            std.mem.eql(u8, self.api, other.api) and std.mem.eql(u8, self.model, other.model);
    }
};

const ScopeStamp = enum(u64) { _ };

const ScopeStampIssuer = struct {
    next: std.atomic.Value(u64) = std.atomic.Value(u64).init(1),

    fn issue(self: *ScopeStampIssuer) ?ScopeStamp {
        const limit = std.math.maxInt(u64);
        var number = self.next.load(.monotonic);
        while (number < limit) {
            if (self.next.cmpxchgStrong(number, number + 1, .monotonic, .monotonic)) |observed| {
                number = observed;
                continue;
            }
            return @enumFromInt(number);
        }
        return null;
    }
};

var scope_stamp_issuer: ScopeStampIssuer = .{};

const HistorySelectionStamp = enum(u64) { _ };
var history_selection_issuer: ScopeStampIssuer = .{};

fn issueHistorySelectionStamp() ?HistorySelectionStamp {
    const next = history_selection_issuer.issue() orelse return null;
    return @enumFromInt(@intFromEnum(next));
}

/// Process-local consistency checkpoint, not an authorization credential.
/// It borrows no session strings and cannot be persisted across owners.
pub const ActiveHistoryCheckpoint = struct {
    stamp: HistorySelectionStamp,
    ordinal: ?usize,
    rows_before: usize,
};

/// Display rows remain owned after scope replacement; old rows cannot bind a model.
pub const ScopedModelSnapshot = struct {
    rows: []const ModelIdentity,
    stamp: ScopeStamp,
    memory: std.heap.ArenaAllocator,

    pub fn deinit(self: *ScopedModelSnapshot) void {
        self.memory.deinit();
        self.* = undefined;
    }
};

pub const CycleDirection = enum { next, previous };

const Scope = struct {
    memory: std.heap.ArenaAllocator,
    models: []const Model,
    ids: []const ModelIdentity,
    stamp: ?ScopeStamp = null,

    fn init(a: Allocator, requested: []const Model) !Scope {
        if (requested.len > 64) return error.TooManyModels;
        var memory = std.heap.ArenaAllocator.init(a);
        errdefer memory.deinit();
        const arena = memory.allocator();
        const models = try arena.alloc(Model, requested.len);
        const ids = try arena.alloc(ModelIdentity, requested.len);
        for (requested, 0..) |item, i| {
            models[i] = try item.owned(arena);
            ids[i] = models[i].identity();
            for (ids[0..i]) |earlier| if (earlier.eql(ids[i])) return error.DuplicateModel;
        }
        return .{ .memory = memory, .models = models, .ids = ids };
    }

    fn adjacent(self: Scope, current: ?ModelIdentity, direction: CycleDirection) ?usize {
        const n = self.models.len;
        if (n == 0) return null;
        if (current) |id| {
            for (self.ids, 0..) |candidate, i| {
                if (!candidate.eql(id)) continue;
                if (n == 1) return null;
                return if (direction == .next) (i + 1) % n else (i + n - 1) % n;
            }
        }
        return if (direction == .next) 0 else n - 1;
    }
};

fn pricing(a: Allocator, rates: ?ai.pricing.Rates, image_rate: ?ImageOutputRate) !?ai.pricing.PriceBook {
    var copy = rates orelse {
        if (image_rate != null) return error.InvalidModelCost;
        return null;
    };
    if (image_rate) |image| try image.validate();
    try copy.validate();
    if (copy.tiers) |tiers| copy.tiers = try a.dupe(ai.pricing.Tier, tiers);
    return .{ .rates = copy, .source = .local, .image_output_rate = image_rate };
}

fn toolSet(requested: []const ReadTool) ToolSet {
    var selected = ToolSet.initEmpty();
    for (requested) |tool| selected.insert(tool);
    return selected;
}

fn toolNames(buffer: [][]const u8, selected: ToolSet) []const []const u8 {
    var i: usize = 0;
    var it = selected.iterator();
    while (it.next()) |tool| {
        buffer[i] = @tagName(tool);
        i += 1;
    }
    return buffer[0..i];
}

pub const QueueKind = agent.inbox.Kind;
pub const QueueMode = agent.inbox.Mode;
pub const QueueLaneInventory = agent.inbox.LaneInventory;
pub const QueueInventory = agent.inbox.Inventory;

pub const QueueDraftKind = agent.inbox.PendingDraftKind;
pub const QueueLanePreview = agent.inbox.PendingLanePreview;

/// Non-executable extension text. Bytes need only outlive the call.
pub const CustomMessage = struct {
    custom_type: []const u8,
    content: []const u8,
    /// This controls presentation only. Future turns still send the content
    /// to the configured client as user-level context.
    display: bool,

    fn validateForStorage(message: CustomMessage) !void {
        if (!agent.session.validLabel(message.custom_type)) return error.InvalidCustomType;
        if (message.content.len > 64 * 1024) return error.CustomMessageTooLarge;
        if (std.mem.trim(u8, message.content, " \r\n\t").len != 0) try validate(message.content);
    }
};

/// Binary attachments, not paths or URLs. Bytes need only outlive the call.
pub const Input = struct {
    text: []const u8 = "",
    images: []const []const u8 = &.{},
};

/// Only queued text is copied here. Image-only inputs have empty text.
pub const QueueSnapshot = struct {
    memory: std.heap.ArenaAllocator,
    steering: []const []const u8,
    follow_up: []const []const u8,

    pub fn deinit(self: *QueueSnapshot) void {
        self.memory.deinit();
        self.* = undefined;
    }
};

/// Borrowed pending text and lane order from one owning SDK session. Empty
/// text for an uncaptioned image is the same as getQueue; no image data.
pub const PendingQueueText = struct {
    steering: []const []const u8,
    follow_up: []const []const u8,
};

/// An explicitly registered synchronous read-only host callback. Its borrowed
/// text expires on return; copy it if needed. Read-only queue snapshots and
/// inspection are allowed. Do not reenter queue mutations, prompts or
/// session management, or move/deinitialize the owning session in this call.
/// Legacy mutations reached against this contract keep their usual result;
/// delivery never nests and can reconcile once after the borrow ends.
pub const PendingQueueListener = struct {
    context: ?*anyopaque = null,
    receive: *const fn (?*anyopaque, PendingQueueText) void,
};

/// A compile-time host callback selected by an explicit inert manifest. The
/// runtime never imports code from the manifest, searches paths, or assigns
/// tools or data permissions. A callback is trusted native application code.
pub const NativeExtension = struct {
    id: []const u8,
    manifest: []const u8,
    context: ?*anyopaque = null,
    receive: *const fn (?*anyopaque, NativeLifecycleEvent) void,
    /// Explicitly selected by lifecycle-prompt-outcomes or lifecycle-prompt-activity.
    observe_prompt: ?*const fn (?*anyopaque, NativePromptOutcome) void = null,
    /// Requires lifecycle-prompt-activity and an outcome observer. Synchronous,
    /// trusted host code; no prompt or tool details and no session handle.
    observe_activity: ?*const fn (?*anyopaque, NativePromptActivity) void = null,
    /// Requires an explicit v2 session-transitions interest. This callback sees
    /// completed structural changes only and cannot veto or amend a session.
    observe_session: ?*const fn (?*anyopaque, NativeSessionChange) void = null,
    /// Requires the v2 session-preflight interest. This trusted synchronous
    /// callback receives only its supplied host context and an operation kind.
    /// It may refuse, not amend or start a transition. Do not reenter the SDK.
    before_session_transition: ?*const fn (?*anyopaque, NativeSessionOperation) NativeSessionDecision = null,
    /// Requires the v2 read-execution interest. This synchronous callback
    /// cannot grant a read; keep context alive and do not reenter the session.
    observe_read_execution: ?*const fn (?*anyopaque, NativeReadExecution) void = null,
    /// Optional display metadata of this admitted lease, borrowed during
    /// construction only. It does not make any command executable.
    commands: []const NativeCommandDescriptor = &.{},
};

pub const NativeCommandDescriptor = struct {
    name: []const u8,
    description: ?[]const u8 = null,
};

/// Non-file provenance. The path is a synthetic display label, never a lookup.
pub const NativeCommandSourceInfo = struct {
    extension_id: []const u8,
    path: []const u8,

    pub const source: []const u8 = "native";
    pub const scope: []const u8 = "temporary";
    pub const origin: []const u8 = "top-level";
};

/// An owned metadata copy, not evidence of an active lease after capture.
/// Do not copy this owner; release it with deinit.
pub const NativeCommandSnapshot = struct {
    rows: []const NativeCommandDescriptor = &.{},
    source_info: ?NativeCommandSourceInfo = null,
    memory: ?std.heap.ArenaAllocator = null,

    pub fn deinit(self: *NativeCommandSnapshot) void {
        if (self.memory) |*memory| memory.deinit();
        self.* = .{};
    }
};

/// The preflight subset is limited to selected-entry forks and changed
/// planned tree navigation. This is not another way to authorize either.
pub const NativeSessionOperation = enum { fork, tree };

/// Permit only continues the original validation and Store transaction.
pub const NativeSessionDecision = enum { permit, refuse };

/// Redacted summary of a prompt that entered the engine. No error details,
/// session state, message content or extension privileges are provided.
pub const NativePromptOutcome = enum { succeeded, aborted, failed };

/// Ordered structural milestones during one SDK prompt. An entry mark is
/// not a disk persistence guarantee. No message, token, path, tool name,
/// argument, identifier, response code, timing or provider material.
/// The legacy tool_started mark is preflight, not proof a tool ran.
pub const NativePromptActivity = enum {
    prompt_started,
    user_entry,
    assistant_entry,
    tool_started,
    tool_result,
    retry_started,
    retry_finished,
    compaction_started,
    compaction_finished,
    turn_limit_reached,

    fn fromEngine(kind: agent.EventKind) ?NativePromptActivity {
        return switch (kind) {
            .user => .user_entry,
            .assistant => .assistant_entry,
            .tool_call => .tool_started,
            .tool_result => .tool_result,
            .auto_retry_start => .retry_started,
            .auto_retry_end => .retry_finished,
            .compaction_start => .compaction_started,
            .compaction_end => .compaction_finished,
            .turn_limit => .turn_limit_reached,
            .text_delta, .done => null,
        };
    }
};

/// An existing operation committed its state in the session facade. A
/// persistent Store has completed its existing save; an in-memory Store
/// remains in memory. No path, ID, label, text, tool, provider or handle.
pub const NativeSessionChange = enum {
    created,
    renamed,
    cloned,
    forked,
    switched,
    imported,
    tree_moved,
    compacted,
};

/// Paired start and return from the existing bounded file reader after
/// authorization and parameter/path checks. A failed I/O attempt also returns
/// a finish mark. Arguments, paths, bytes and success/error are not reported.
pub const NativeReadExecution = agent.tools.ReadExecution;

pub const NativeLifecycleEvent = struct {
    /// Borrowed for this call only. No session identifiers, prompts, paths,
    /// provider details or tools are available through this API.
    extension_id: []const u8,
    kind: enum { session_start, shutdown },
};

const NativeInterest = enum { lifecycle, prompt_outcomes, prompt_activity, session_transitions, read_execution, session_preflight };
const NativeInterests = std.enums.EnumSet(NativeInterest);

fn nativeInterestName(name: []const u8) ?NativeInterest {
    if (std.mem.eql(u8, name, "lifecycle")) return .lifecycle;
    if (std.mem.eql(u8, name, "prompt-outcomes")) return .prompt_outcomes;
    if (std.mem.eql(u8, name, "prompt-activity")) return .prompt_activity;
    if (std.mem.eql(u8, name, "session-transitions")) return .session_transitions;
    if (std.mem.eql(u8, name, "read-execution")) return .read_execution;
    if (std.mem.eql(u8, name, "session-preflight")) return .session_preflight;
    return null;
}

fn manifestInterests(decoded: std.json.Value, version: i64) !NativeInterests {
    var flags: NativeInterests = NativeInterests.initEmpty();
    switch (version) {
        1 => {
            const selected = decoded.object.get("capability") orelse return error.InvalidNativeExtensionManifest;
            if (selected != .string) return error.InvalidNativeExtensionManifest;
            flags.insert(.lifecycle);
            if (std.mem.eql(u8, selected.string, "lifecycle")) return flags;
            flags.insert(.prompt_outcomes);
            if (std.mem.eql(u8, selected.string, "lifecycle-prompt-outcomes")) return flags;
            flags.insert(.prompt_activity);
            if (std.mem.eql(u8, selected.string, "lifecycle-prompt-activity")) return flags;
            return error.NativeExtensionNotAuthorized;
        },
        2 => {
            const interests = decoded.object.get("capabilities") orelse return error.InvalidNativeExtensionManifest;
            const maximum = std.meta.fields(NativeInterest).len;
            if (interests != .array or interests.array.items.len == 0 or interests.array.items.len > maximum)
                return error.InvalidNativeExtensionManifest;
            if (interests.array.items.len == maximum) {
                // Preserve the old length refusal unless the caller opted into the new interest.
                const requested = blk: {
                    for (interests.array.items) |item| {
                        if (item == .string and std.mem.eql(u8, item.string, "session-preflight")) break :blk true;
                    }
                    break :blk false;
                };
                if (!requested) return error.InvalidNativeExtensionManifest;
            }
            for (interests.array.items) |item| {
                if (item != .string) return error.InvalidNativeExtensionManifest;
                const key = nativeInterestName(item.string) orelse return error.NativeExtensionNotAuthorized;
                if (flags.contains(key)) return error.InvalidNativeExtensionManifest;
                flags.insert(key);
            }
            if (!flags.contains(.lifecycle) or (flags.contains(.prompt_activity) and !flags.contains(.prompt_outcomes)))
                return error.NativeExtensionNotAuthorized;
            return flags;
        },
        else => return error.InvalidNativeExtensionManifest,
    }
}

const max_native_command_declarations: usize = 32;
const max_native_command_name_bytes: usize = 64;
const max_native_command_description_bytes: usize = 256;

// Both callers own an arena with error cleanup for any partial copies.
fn copyNativeCommandRow(arena: Allocator, row: NativeCommandDescriptor) !NativeCommandDescriptor {
    return .{
        .name = try arena.dupe(u8, row.name),
        .description = if (row.description) |description| try arena.dupe(u8, description) else null,
    };
}

fn ownNativeCommandRows(arena: Allocator, declarations: []const NativeCommandDescriptor) ![]const NativeCommandDescriptor {
    if (declarations.len > max_native_command_declarations) return error.NativeCommandDeclarationLimit;
    if (declarations.len == 0) return &.{};

    // Validate every raw declaration before copying any rows. A repeated raw
    // key replaces the descriptor at its first slot, like one extension Map.
    var indices: [max_native_command_declarations]usize = undefined;
    var count: usize = 0;
    for (declarations, 0..) |row, raw_index| {
        if (row.name.len == 0 or row.name.len > max_native_command_name_bytes)
            return error.InvalidNativeCommandName;
        for (row.name) |c| switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '_', '.', ':', '-' => {},
            else => return error.InvalidNativeCommandName,
        };
        if (row.description) |description| {
            if (description.len > max_native_command_description_bytes or
                (description.len != 0 and !agent.session.validLabel(description)))
                return error.InvalidNativeCommandDescription;
        }

        var existing: ?usize = null;
        for (indices[0..count], 0..) |index, slot| {
            if (std.mem.eql(u8, declarations[index].name, row.name)) {
                existing = slot;
                break;
            }
        }
        indices[existing orelse count] = raw_index;
        if (existing == null) count += 1;
    }
    const rows = try arena.alloc(NativeCommandDescriptor, count);
    for (rows, indices[0..count]) |*row, index| row.* = try copyNativeCommandRow(arena, declarations[index]);
    return rows;
}

const NativeExtensionLease = struct {
    id: []const u8,
    context: ?*anyopaque,
    receive: *const fn (?*anyopaque, NativeLifecycleEvent) void,
    observe_prompt: ?*const fn (?*anyopaque, NativePromptOutcome) void,
    observe_activity: ?*const fn (?*anyopaque, NativePromptActivity) void,
    observe_session: ?*const fn (?*anyopaque, NativeSessionChange) void,
    observe_read_execution: ?*const fn (?*anyopaque, NativeReadExecution) void,
    before_session_transition: ?*const fn (?*anyopaque, NativeSessionOperation) NativeSessionDecision,
    commands: []const NativeCommandDescriptor,

    fn open(a: Allocator, extension: NativeExtension) !NativeExtensionLease {
        if (extension.id.len == 0 or extension.id.len > 64 or extension.manifest.len == 0 or extension.manifest.len > 4096)
            return error.InvalidNativeExtensionManifest;
        for (extension.id) |c| {
            if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '-' and c != '.') return error.InvalidNativeExtensionManifest;
        }
        @import("ai/wire.zig").checkJson(a, extension.manifest) catch |err| return if (err == error.OutOfMemory) err else error.InvalidNativeExtensionManifest;
        const decoded = std.json.parseFromSliceLeaky(std.json.Value, a, extension.manifest, .{}) catch |err| return if (err == error.OutOfMemory) err else error.InvalidNativeExtensionManifest;
        if (decoded != .object or decoded.object.count() != 3) return error.InvalidNativeExtensionManifest;
        const id = decoded.object.get("id") orelse return error.InvalidNativeExtensionManifest;
        const version = decoded.object.get("version") orelse return error.InvalidNativeExtensionManifest;
        if (id != .string or version != .integer) return error.InvalidNativeExtensionManifest;
        if (!std.mem.eql(u8, extension.id, id.string)) return error.NativeExtensionNotAuthorized;
        const flags = try manifestInterests(decoded, version.integer);
        if (flags.contains(.prompt_outcomes) != (extension.observe_prompt != null) or
            flags.contains(.prompt_activity) != (extension.observe_activity != null) or
            flags.contains(.session_transitions) != (extension.observe_session != null) or
            flags.contains(.read_execution) != (extension.observe_read_execution != null) or
            flags.contains(.session_preflight) != (extension.before_session_transition != null))
            return error.NativeExtensionNotAuthorized;
        const commands = try ownNativeCommandRows(a, extension.commands);
        return .{
            .id = try a.dupe(u8, extension.id),
            .context = extension.context,
            .receive = extension.receive,
            .observe_prompt = extension.observe_prompt,
            .observe_activity = extension.observe_activity,
            .observe_session = extension.observe_session,
            .observe_read_execution = extension.observe_read_execution,
            .before_session_transition = extension.before_session_transition,
            .commands = commands,
        };
    }

    fn notify(self: NativeExtensionLease, kind: @FieldType(NativeLifecycleEvent, "kind")) void {
        self.receive(self.context, .{ .extension_id = self.id, .kind = kind });
    }
};

pub const Options = struct {
    /// Borrowed until model replacement or session deinit. Its transport is the caller's choice.
    client: ai.ModelClient,
    /// The host explicitly attaches one trusted native lifecycle callback.
    /// Only context is borrowed until detach/deinit. Keep it valid, and do
    /// not call back into this session from the lifecycle callback.
    native_extension: ?NativeExtension = null,
    /// Other option strings are copied. No transcript is saved by default.
    cwd: []const u8 = ".",
    directory: ?[]const u8 = null,
    /// In a persistent directory, resume this exact ID or create it if absent.
    id: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    api: ?[]const u8 = null,
    system: []const u8 = agent.default_system_prompt,
    /// Same system-prompt guidance as the CLI; not a provider reasoning token budget.
    thinking_level: []const u8 = "off",
    context: []const u8 = "",
    /// Only opt in for trusted data. Read-only does not sandbox the filesystem.
    tools: []const ReadTool = &.{},
    /// A synchronous veto of an already enabled built-in read, not a grant.
    /// Path admission (which may inspect metadata) and parameter checks come
    /// first. The callback receives only its trusted, caller-supplied context,
    /// borrowed until deinit. It runs under ordinary prompt/queue admission;
    /// do not reenter this session. This is not a process sandbox.
    read_policy: ?ReadPolicy = null,
    /// Explicit absolute home for tilde-prefixed paths in granted read tools.
    /// No environment lookup; null keeps a literal tilde.
    tool_home: ?[]const u8 = null,
    max_turns: usize = 16,
    stream: bool = true,
    allow_images: bool = false,
    retry: agent.loop.RetryPolicy = .{},
    /// Optional USD per million tokens. A copy is validated at construction.
    cost: ?ai.pricing.Rates = null,
    /// Requires cost and a complete typed split from the injected client for each estimate.
    image_output_rate: ?ImageOutputRate = null,
    steering_mode: QueueMode = .@"one-at-a-time",
    follow_up_mode: QueueMode = .@"one-at-a-time",
    auto_compact: bool = false,
    compaction: agent.budget.Policy = .{},
};

/// The strings in an event are borrowed for the callback only. They can
/// contain user or tool data. Provider-private continuations are not exposed.
pub const Event = struct {
    kind: agent.EventKind,
    request_timestamp_ms: ?i64,
    duration_ms: ?f64,
    text: []const u8,
    entry_id: ?[]const u8,
    tool_name: []const u8,
    tool_call_id: []const u8,
    is_error: bool,
    usage: ?ai.Usage,
    compaction: ?agent.compaction.Result,
    /// Scalar metadata for hard-limited read results, not another copy of the text.
    read_truncation: ?ReadTruncation = null,
    search_details: ?SearchDetails = null,
    attempt: usize = 0,
    max_attempts: usize = 0,
    delay_ms: usize = 0,
};

fn projectListenerEvent(value: agent.AgentEvent) Event {
    return .{
        .kind = value.kind,
        .request_timestamp_ms = value.request_timestamp_ms,
        .duration_ms = if (value.entry) |e| e.duration_ms else null,
        .text = value.text,
        .entry_id = if (value.entry) |e| e.id else null,
        .tool_call_id = value.id,
        .tool_name = value.name,
        .is_error = value.is_error,
        .usage = if (value.entry) |e| e.usage else null,
        .compaction = value.compacted,
        .read_truncation = value.truncation,
        .search_details = value.search_details,
        .attempt = value.attempt,
        .max_attempts = value.max_attempts,
        .delay_ms = value.delay_ms,
    };
}

pub const Listener = struct {
    context: ?*anyopaque = null,
    receive: *const fn (?*anyopaque, Event) void,

    fn deliver(self: Listener, value: agent.AgentEvent) void {
        self.receive(self.context, projectListenerEvent(value));
    }
};

/// An explicit per-call observation of a newly committed custom record.
/// The entry ID and message strings borrow that record during this callback only.
pub const CustomCommitEvent = struct {
    kind: enum { message_start, message_end },
    entry_id: []const u8,
    message: CustomMessage,
};

pub const CustomCommitListener = struct {
    context: ?*anyopaque = null,
    receive: *const fn (?*anyopaque, CustomCommitEvent) void,
};

pub const PerCallListenerDecision = enum { continue_receiving, stop_receiving };

pub const PerCallListener = struct {
    context: ?*anyopaque = null,
    receive: *const fn (?*anyopaque, Event) PerCallListenerDecision,
};

/// Direct SDK caller's outcome, not an observation of provider delivery.
pub const PromptCompletion = union(enum) {
    not_started: anyerror,
    aborted,
    run_failed: anyerror,
    completed: agent.RunResult,
    turn_limit: agent.RunResult,

    /// Use the same allocator as the prompt's owning session.
    pub fn deinit(self: *PromptCompletion, allocator: Allocator) void {
        switch (self.*) {
            .completed => |*result| result.deinit(allocator),
            .turn_limit => |*result| result.deinit(allocator),
            else => {},
        }
        self.* = undefined;
    }
};

pub const DeferredCustomAdmission = enum { staged };

/// The auxiliary append is independent of the old prompt result.
pub const DeferredCustomSettlement = union(enum) {
    not_staged,
    stage_refused: anyerror,
    discarded: enum { not_started, aborted, run_failed, turn_limit, owner_changed },
    append_refused: anyerror,
    committed,
};

pub const PromptWithDeferredCustom = struct {
    prompt: PromptCompletion,
    custom: DeferredCustomSettlement,

    /// Use the same allocator as the prompt's owning session.
    pub fn deinit(self: *PromptWithDeferredCustom, allocator: Allocator) void {
        self.prompt.deinit(allocator);
        self.* = undefined;
    }
};

const DeferredCustomStage = struct {
    gpa: Allocator,
    message: ?CustomMessage = null,
    fifo: ?*DeferredCustomFifo = null,
    refused: ?anyerror = null,
    store_owner: ?*const agent.session.Store = null,
    destination_allocation: ?usize = null,
    stamp: ?HistorySelectionStamp = null,
    // Native Store IDs are bounded to 128 bytes. Keep this private and copy
    // it: a valid same-owner projection may release the old ID allocation.
    owner_id: [128]u8 = undefined,
    owner_id_len: usize = 0,

    fn clear(self: *DeferredCustomStage) void {
        if (self.message) |message| {
            self.gpa.free(message.custom_type);
            self.gpa.free(message.content);
        }
        self.message = null;
        self.store_owner = null;
        self.destination_allocation = null;
        self.stamp = null;
        self.owner_id_len = 0;
    }

    fn admit(self: *DeferredCustomStage, owner: *AgentSession, message: CustomMessage) !DeferredCustomAdmission {
        if (self.refused != null) return error.DeferredCustomAdmissionClosed;
        self.copyOne(owner, message) catch |err| {
            self.clear();
            self.refused = err;
            return err;
        };
        return .staged;
    }

    fn copyOne(self: *DeferredCustomStage, owner: *AgentSession, message: CustomMessage) !void {
        if (owner.queue.aborted()) return error.Aborted;
        if (self.message != null) return error.DeferredCustomAlreadyStaged;
        try message.validateForStorage();
        const id = owner.store.session.id;
        if (id.len == 0 or id.len > self.owner_id.len) return error.DeferredCustomOwnerChanged;
        const kind = try self.gpa.dupe(u8, message.custom_type);
        errdefer self.gpa.free(kind);
        const content = try self.gpa.dupe(u8, message.content);
        @memcpy(self.owner_id[0..id.len], id);
        self.owner_id_len = id.len;
        self.store_owner = &owner.store;
        self.destination_allocation = destinationAllocation(owner);
        self.stamp = owner.history_selection_stamp;
        self.message = .{ .custom_type = kind, .content = content, .display = message.display };
    }

    fn destinationAllocation(owner: *const AgentSession) ?usize {
        // A projection keeps the same destination allocation; reopening
        // even the same ID owns a different one. Never read or copy the path.
        return if (owner.store.path) |owned| @intFromPtr(owned.ptr) else null;
    }

    fn sameOwner(self: *const DeferredCustomStage, owner: *const AgentSession) bool {
        return self.store_owner == &owner.store and self.destination_allocation == destinationAllocation(owner) and
            self.stamp == owner.history_selection_stamp and
            std.mem.eql(u8, self.owner_id[0..self.owner_id_len], owner.store.session.id);
    }
};

const DeferredCustomFifo = struct {
    rows: [8]CustomMessage = undefined,
    count: usize = 0,
    content_bytes: usize = 0,

    fn clear(self: *DeferredCustomFifo, gpa: Allocator) void {
        for (self.rows[0..self.count]) |message| {
            gpa.free(message.custom_type);
            gpa.free(message.content);
        }
        self.count = 0;
        self.content_bytes = 0;
    }

    fn admit(self: *DeferredCustomFifo, slot: *DeferredCustomStage, owner: *AgentSession, message: CustomMessage) !DeferredCustomAdmission {
        if (slot.refused != null) return error.DeferredCustomAdmissionClosed;
        self.copyOne(slot, owner, message) catch |err| {
            self.clear(slot.gpa);
            slot.clear();
            slot.refused = err;
            return err;
        };
        return .staged;
    }

    fn copyOne(self: *DeferredCustomFifo, slot: *DeferredCustomStage, owner: *AgentSession, message: CustomMessage) !void {
        if (owner.queue.aborted()) return error.Aborted;
        try message.validateForStorage();
        if (self.count == self.rows.len) return error.TooManyDeferredCustomMessages;
        if (message.content.len > 64 * 1024 - self.content_bytes) return error.DeferredCustomBatchTooLarge;
        const id = owner.store.session.id;
        if (id.len == 0 or id.len > slot.owner_id.len) return error.DeferredCustomOwnerChanged;
        if (self.count != 0 and !slot.sameOwner(owner)) return error.DeferredCustomOwnerChanged;
        const kind = try slot.gpa.dupe(u8, message.custom_type);
        errdefer slot.gpa.free(kind);
        const content = try slot.gpa.dupe(u8, message.content);
        if (self.count == 0) {
            @memcpy(slot.owner_id[0..id.len], id);
            slot.owner_id_len = id.len;
            slot.store_owner = &owner.store;
            slot.destination_allocation = DeferredCustomStage.destinationAllocation(owner);
            slot.stamp = owner.history_selection_stamp;
        }
        self.rows[self.count] = .{ .custom_type = kind, .content = content, .display = message.display };
        self.count += 1;
        self.content_bytes += message.content.len;
    }
};

const CallListener = union(enum) {
    legacy: Listener,
    controlled: PerCallListener,
    deferred_custom: struct { listener: Listener, stage: *DeferredCustomStage },

    fn deliver(self: CallListener, owner: *AgentSession, value: agent.AgentEvent) PerCallListenerDecision {
        return switch (self) {
            .legacy => |local| blk: {
                local.deliver(value);
                break :blk .continue_receiving;
            },
            .controlled => |local| local.receive(local.context, projectListenerEvent(value)),
            .deferred_custom => |local| blk: {
                std.debug.assert(owner.deferred_custom_delivery == null);
                owner.deferred_custom_delivery = local.stage;
                defer owner.deferred_custom_delivery = null;
                local.listener.deliver(value);
                break :blk .continue_receiving;
            },
        };
    }
};

/// Opaque ID scoped to the AgentSession that created it.
pub const Subscription = enum(u64) { _ };
const SubscriptionIssuer = struct {
    next_number: std.atomic.Value(u64) = std.atomic.Value(u64).init(1),

    fn exhausted(self: *const SubscriptionIssuer) bool {
        return self.next_number.load(.monotonic) == std.math.maxInt(u64);
    }

    fn issue(self: *SubscriptionIssuer) error{TooManyListeners}!Subscription {
        const limit = std.math.maxInt(u64);
        var next = self.next_number.load(.monotonic);
        while (next < limit) {
            if (self.next_number.cmpxchgStrong(next, next + 1, .monotonic, .monotonic)) |observed| {
                next = observed;
                continue;
            }
            return @enumFromInt(next);
        }
        return error.TooManyListeners;
    }
};

var subscription_issuer: SubscriptionIssuer = .{};

const ObserverSlot = struct {
    key: Subscription,
    listener: ?Listener,
};

/// Read-only, borrowed identity and activity. Strings are valid only until
/// the next session mutation, or callback return when observed in a listener.
pub const State = struct {
    session_id: []const u8,
    session_name: ?[]const u8,
    session_file: ?[]const u8,
    active_leaf: ?[]const u8,
    provider: ?[]const u8,
    model: ?[]const u8,
    api: ?[]const u8,
    thinking_level: []const u8,
    streaming_enabled: bool,
    running: bool,
    compacting: bool,
    retrying: bool,
    auto_retry: bool,
    auto_compact: bool,
    pending_messages: usize,
    steering_mode: QueueMode,
    follow_up_mode: QueueMode,
    active_tools: ToolSet,
};

const Delivery = struct {
    session: *AgentSession,
    local: ?CallListener,
    completed_receipt: bool = false,

    fn dispatch(raw: ?*anyopaque, event: agent.AgentEvent) void {
        const delivery: *Delivery = @ptrCast(@alignCast(raw.?));
        if (event.kind == .done) {
            // The stored run still owes its final save. No borrowed text
            // needs to survive the engine callback.
            delivery.completed_receipt = true;
            return;
        }
        delivery.deliver(event);
    }

    fn deliver(delivery: *Delivery, event: agent.AgentEvent) void {
        // Registration and resizing are disabled during dispatch. Removal
        // disarms its slot immediately, including later in this same event.
        for (delivery.session.observers.items) |*slot| {
            if (slot.listener) |listener| listener.deliver(event);
        }
        if (delivery.local) |local| {
            if (local.deliver(delivery.session, event) == .stop_receiving) delivery.local = null;
        }
        if (NativePromptActivity.fromEngine(event.kind)) |activity|
            delivery.session.notifyNativeActivity(activity);
    }
};

fn copied(a: Allocator, text: ?[]const u8) !?[]const u8 {
    return if (text) |v| try a.dupe(u8, v) else null;
}

/// A review of the existing structural navigation action. The history
/// checkpoint is a consistency fence, not a grant or numeric usage view.
pub const PreparedTreeNavigation = struct {
    preview: TreeNavigation,
    origin: ActiveHistoryCheckpoint,
    origin_sequence: u64,
    target_ordinal: usize,

    pub fn deinit(self: *PreparedTreeNavigation) void {
        self.preview.deinit();
        self.* = undefined;
    }
};

/// An owned, detached review. Only numeric plan metadata is public.
/// Keep its allocator alive, do not copy the lease, and call deinit.
pub const PreparedManualCompaction = struct {
    preview: agent.compaction.Preview,
    seal: *OpaqueSeal,

    const OpaqueSeal = opaque {};
    const OwnedSeal = struct {
        allocator: Allocator,
        proof: *agent.compaction.ManualReviewProof,
        options: agent.compaction.CompactOptions,
        origin: ActiveHistoryCheckpoint,
        sequence: u64,
        originals: agent.Session.OriginalUsageCursor,
    };

    fn binding(self: *const PreparedManualCompaction) *const OwnedSeal {
        return @ptrCast(@alignCast(self.seal));
    }

    pub fn deinit(self: *PreparedManualCompaction) void {
        const state: *OwnedSeal = @ptrCast(@alignCast(self.seal));
        state.proof.deinit();
        const allocator = state.allocator;
        allocator.free(state.options.focus);
        allocator.destroy(state);
        self.* = undefined;
    }
};

const PreparedTreeInputs = struct {
    const max_rows = 4096;
    const max_identifier_bytes = 256 * 1024;
    const max_draft_bytes = 8 * 1024 * 1024;

    active: ?usize,
    target: usize,

    const Scan = struct {
        remaining_rows: usize = PreparedTreeInputs.max_rows,
        remaining_bytes: usize = PreparedTreeInputs.max_identifier_bytes,

        fn verify(self: *Scan, session: *const agent.Session, first: ?[]const u8, explicit: bool) !?usize {
            var current = first;
            var before = session.entries.items.len;
            var origin: ?usize = null;
            while (current) |id| {
                if (self.remaining_rows == 0 or id.len > self.remaining_bytes)
                    return error.PreparedTreeNavigationLimit;
                const position = session.index.get(id) orelse
                    return if (origin == null and explicit) error.UnknownEntry else error.InvalidSession;
                if (position >= before) return error.InvalidSession;
                const row = &session.entries.items[position];
                if (!std.mem.eql(u8, row.id, id)) return error.InvalidSession;
                if (origin == null) origin = position;
                self.remaining_rows -= 1;
                self.remaining_bytes -= id.len;
                before = position;
                current = row.parent_id;
            }
            return origin;
        }
    };

    fn inspect(session: *const agent.Session, target_id: []const u8) !PreparedTreeInputs {
        var scan: Scan = .{};
        const target = (try scan.verify(session, target_id, true)) orelse return error.UnknownEntry;
        const chosen = &session.entries.items[target];
        if (TreeNavigation.editsInput(chosen) and chosen.content.len > max_draft_bytes)
            return error.PreparedTreeNavigationLimit;
        return .{
            .active = try scan.verify(session, session.lastEntryId(), false),
            .target = target,
        };
    }
};

/// Owned result of previewTreeNavigation or navigateTree. Leaving IDs are
/// chronological, from the first excluded ancestor to the old leaf. Hidden
/// custom text is private even when its presentation flag is false.
pub const TreeNavigation = struct {
    memory: std.heap.ArenaAllocator,
    target_id: []const u8,
    previous_leaf: ?[]const u8,
    new_leaf: ?[]const u8,
    common_ancestor: ?[]const u8,
    leaving_ids: []const []const u8,
    editor_text: ?[]const u8,
    custom_display: ?bool,

    pub fn deinit(self: *TreeNavigation) void {
        self.memory.deinit();
        self.* = undefined;
    }

    fn editsInput(row: *const agent.SessionEntry) bool {
        // A synthetic summary is not a prompt even though the model sees
        // it at user authority. A replayed user turn remains editable.
        return row.kind != .summary and (std.mem.eql(u8, row.role, "custom") or std.mem.eql(u8, row.role, "user"));
    }

    fn editorSourceText(row: *const agent.SessionEntry) []const u8 {
        if (row.kind != .message or !std.mem.eql(u8, row.role, "user")) return row.content;
        const authored = row.projected_assistant_rpc_text orelse return row.content;
        if (authored.len > row.content.len or agent.transcript.hidden(row) != null) return row.content;
        var candidate = row.*;
        candidate.content = authored;
        return if (agent.transcript.hidden(&candidate) == null) authored else row.content;
    }

    fn sameOptionalText(left: ?[]const u8, right: ?[]const u8) bool {
        if (left) |present| return std.mem.eql(u8, present, right orelse return false);
        return right == null;
    }

    fn matchesReview(actual: *const TreeNavigation, reviewed: *const TreeNavigation) bool {
        if (!std.mem.eql(u8, actual.target_id, reviewed.target_id) or
            !sameOptionalText(actual.previous_leaf, reviewed.previous_leaf) or
            !sameOptionalText(actual.new_leaf, reviewed.new_leaf) or
            !sameOptionalText(actual.common_ancestor, reviewed.common_ancestor) or
            !sameOptionalText(actual.editor_text, reviewed.editor_text) or
            actual.custom_display != reviewed.custom_display or actual.leaving_ids.len != reviewed.leaving_ids.len)
            return false;
        for (actual.leaving_ids, reviewed.leaving_ids) |left, right| {
            if (!std.mem.eql(u8, left, right)) return false;
        }
        return true;
    }

    fn plan(gpa: Allocator, session: *const agent.session.Session, target: []const u8) !TreeNavigation {
        const e = session.entry(target) orelse return error.UnknownEntry;
        const custom = std.mem.eql(u8, e.role, "custom");
        const edit = editsInput(e);
        const next: ?[]const u8 = if (edit) e.parent_id else e.id;
        const old_path = try session.branchEntries(gpa);
        defer gpa.free(old_path);
        const new_path = if (next) |id| try session.branchEntriesAt(gpa, id) else &.{};
        defer if (next != null) gpa.free(new_path);
        var prefix: usize = 0;
        while (prefix < old_path.len and prefix < new_path.len and old_path[prefix] == new_path[prefix]) : (prefix += 1) {}

        var memory = std.heap.ArenaAllocator.init(gpa);
        errdefer memory.deinit();
        const a = memory.allocator();
        const leaving = try a.alloc([]const u8, old_path.len - prefix);
        for (old_path[prefix..], leaving) |entry, *dst| dst.* = try a.dupe(u8, entry.id);
        return .{
            .target_id = try a.dupe(u8, e.id),
            .previous_leaf = try copied(a, session.lastEntryId()),
            .new_leaf = try copied(a, next),
            .common_ancestor = if (prefix > 0) try a.dupe(u8, old_path[prefix - 1].id) else null,
            .leaving_ids = leaving,
            .editor_text = if (edit) try a.dupe(u8, editorSourceText(e)) else null,
            .custom_display = if (custom) e.display else null,
            .memory = memory,
        };
    }
};

pub const BranchCopySelection = union(enum) {
    active,
    inclusive_entry: []const u8,
    empty_root,
};

/// Physical rows only, never presentation, model context or usage counts.
pub const StoredBranchComparison = struct {
    shared_prefix_rows: usize,
    active_only_rows: usize,
    target_only_rows: usize,

    pub const maximum_rows_per_ancestry = PreparedTreeInputs.max_rows;
    pub const maximum_identifier_bytes_per_ancestry = PreparedTreeInputs.max_identifier_bytes;

    const Walk = struct {
        tip: ?usize,
        rows: usize,

        fn inspect(session: *const agent.Session, first: ?[]const u8, explicit: bool) !Walk {
            var scan: PreparedTreeInputs.Scan = .{};
            const position = scan.verify(session, first, explicit) catch |err| return switch (err) {
                error.PreparedTreeNavigationLimit => error.StoredBranchComparisonLimit,
                else => err,
            };
            return .{ .tip = position, .rows = maximum_rows_per_ancestry - scan.remaining_rows };
        }

        fn ascend(self: *Walk, session: *const agent.Session) !void {
            const position = self.tip orelse return error.InvalidSession;
            if (self.rows == 0 or position >= session.entries.items.len) return error.InvalidSession;
            const row = &session.entries.items[position];
            self.tip = if (row.parent_id) |id| blk: {
                const parent = session.index.get(id) orelse return error.InvalidSession;
                if (parent >= position or !std.mem.eql(u8, session.entries.items[parent].id, id))
                    return error.InvalidSession;
                break :blk parent;
            } else null;
            self.rows -= 1;
        }
    };

    fn compare(session: *const agent.Session, active_path: Walk, target_path: Walk) !StoredBranchComparison {
        var active = active_path;
        var target = target_path;
        var common: usize = 0;
        // Each already-checked parent lowers its physical ordinal. Advance
        // only the larger ordinal; if the chains meet, all earlier rows
        // belong to the same physical prefix.
        while (active.tip) |left| {
            const right = target.tip orelse break;
            if (left == right) {
                if (active.rows != target.rows) return error.InvalidSession;
                common = active.rows;
                break;
            }
            if (left > right) try active.ascend(session) else try target.ascend(session);
        }
        return .{
            .shared_prefix_rows = common,
            .active_only_rows = active_path.rows - common,
            .target_only_rows = target_path.rows - common,
        };
    }
};

const max_branch_copy_rows = 4096;
const max_branch_copy_bytes = 8 * 1024 * 1024;

fn boundBranchCopy(owner: *const agent.Session, tip: ?[]const u8) !void {
    var bytes = owner.cwd.len +| owner.name.len;
    if (owner.parent_session) |parent| bytes +|= parent.len;
    if (bytes > max_branch_copy_bytes) return error.BranchCopyLimit;
    var current = tip;
    var before = owner.entries.items.len;
    var count: usize = 0;
    while (current) |id| {
        if (count == max_branch_copy_rows or id.len > max_branch_copy_bytes)
            return error.BranchCopyLimit;
        const position = owner.index.get(id) orelse
            return if (count == 0) error.UnknownEntry else error.InvalidSession;
        if (position >= before) return error.InvalidSession;
        const entry = &owner.entries.items[position];
        if (entry.id.len == 0 or !std.mem.eql(u8, entry.id, id)) return error.InvalidSession;
        bytes +|= entry.id.len +| entry.role.len +| entry.content.len;
        for ([_]?[]const u8{
            entry.parent_id,
            entry.tool_call_id,
            entry.tool_calls_json,
            entry.tool_name,
            entry.custom_type,
            entry.label,
            entry.api,
            entry.provider,
            entry.model,
            entry.projected_assistant_rpc_text,
            entry.continuation,
        }) |field| {
            if (field) |value| bytes +|= value.len;
        }
        if (bytes > max_branch_copy_bytes) return error.BranchCopyLimit;
        count += 1;
        before = position;
        current = entry.parent_id;
    }
}

fn validate(text: []const u8) !void {
    if (text.len > 8 * 1024 * 1024) return error.PromptTooLarge;
    if (std.mem.trim(u8, text, " \r\n\t").len == 0) return error.EmptyPrompt;
    if (std.mem.indexOfScalar(u8, text, 0) != null or !std.unicode.utf8ValidateSlice(text)) return error.BinaryInputNotSupported;
}

pub const BranchLinkPage = struct {
    links: []const Link,
    next_entry_id: ?[]const u8,
    completion: Completion,
    memory: std.heap.ArenaAllocator,

    pub const Anchor = union(enum) {
        current,
        entry: []const u8,
    };

    pub const Limits = struct {
        max_rows: usize,
        max_identifier_bytes: usize,
    };

    pub const Link = struct {
        id: []const u8,
        parent_id: ?[]const u8,
    };

    pub const Completion = enum {
        empty_root,
        complete,
        row_limit,
        identifier_byte_limit,
    };

    pub const maximum_rows = 64;
    pub const maximum_identifier_bytes = 8192;

    pub fn deinit(self: *BranchLinkPage) void {
        self.memory.deinit();
        self.* = undefined;
    }

    fn checkedPosition(session: *const agent.session.Session, id: []const u8, before: usize) !usize {
        agent.session.validateSessionId(id) catch return error.InvalidSession;
        const position = session.index.get(id) orelse return error.InvalidSession;
        if (position >= before or position >= session.entries.items.len) return error.InvalidSession;
        if (!std.mem.eql(u8, session.entries.items[position].id, id)) return error.InvalidSession;
        return position;
    }

    fn snapshot(allocator: Allocator, session: *const agent.session.Session, anchor: Anchor, limits: Limits) !BranchLinkPage {
        if (limits.max_rows == 0 or limits.max_rows > maximum_rows or limits.max_identifier_bytes == 0 or
            limits.max_identifier_bytes > maximum_identifier_bytes) return error.InvalidBranchLinkLimits;
        const start = switch (anchor) {
            .current => session.lastEntryId(),
            .entry => |id| blk: {
                agent.session.validateSessionId(id) catch return error.InvalidBranchLinkId;
                if (!session.index.contains(id)) return error.UnknownEntry;
                break :blk id;
            },
        };
        var memory = std.heap.ArenaAllocator.init(allocator);
        errdefer memory.deinit();
        const seed = start orelse return .{
            .links = &.{},
            .next_entry_id = null,
            .completion = .empty_root,
            .memory = memory,
        };
        const first_position = try checkedPosition(session, seed, session.entries.items.len);
        var position = first_position;
        var used: usize = 0;
        var count: usize = 0;
        var completion: Completion = .complete;
        // Both limits are ceilings. Admit a prefix, including its logical
        // continuation bytes, before allocating the actual copied links.
        while (true) {
            const row = &session.entries.items[position];
            const parent_position = if (row.parent_id) |id| try checkedPosition(session, id, position) else null;
            const parent_bytes = if (row.parent_id) |id| id.len else 0;
            const row_bytes = row.id.len + parent_bytes;
            if (row_bytes + parent_bytes > limits.max_identifier_bytes - used) {
                if (count == 0) return error.BranchLinkIdentifierBudgetTooSmall;
                completion = .identifier_byte_limit;
                break;
            }
            used += row_bytes;
            count += 1;
            const parent = parent_position orelse break;
            if (count == limits.max_rows) {
                completion = .row_limit;
                break;
            }
            position = parent;
        }

        const a = memory.allocator();
        const links = try a.alloc(Link, count);
        position = first_position;
        for (links, 0..) |*link, i| {
            const row = &session.entries.items[position];
            link.* = .{
                .id = try a.dupe(u8, row.id),
                .parent_id = try copied(a, row.parent_id),
            };
            if (i + 1 < links.len) {
                position = try checkedPosition(session, row.parent_id orelse return error.InvalidSession, position);
            }
        }
        return .{
            .links = links,
            .next_entry_id = if (completion == .complete) null else links[count - 1].parent_id.?,
            .completion = completion,
            .memory = memory,
        };
    }
};

/// A caller-owned, read-only copy of transcript records. Does not retain
/// mutable session storage or provider-private continuation bytes. Contents
/// (including literal tool arguments and results) can still be sensitive.
pub const History = struct {
    session_id: []const u8,
    name: []const u8,
    leaf: ?[]const u8,
    entries: []const Entry,
    memory: std.heap.ArenaAllocator,

    pub const Entry = struct {
        id: []const u8,
        parent_id: ?[]const u8,
        kind: agent.session.EntryKind,
        role: []const u8,
        content: []const u8,
        tool_call_id: ?[]const u8,
        tool_calls_json: ?[]const u8,
        tool_name: ?[]const u8,
        is_error: bool,
        stop_reason: ?agent.session.StopReason,
        provider: ?[]const u8,
        api: ?[]const u8,
        model: ?[]const u8,
        usage: ?ai.Usage,
        context_reset: bool,
        custom_type: ?[]const u8,
        display: ?bool,
        timestamp_ms: ?i64,
        duration_ms: ?f64,
        source_stamp: ?[24]u8,
        label: ?[]const u8,
        label_stamp: ?[24]u8,

        fn from(a: Allocator, e: *const agent.SessionEntry) !Entry {
            return .{
                .id = try a.dupe(u8, e.id),
                .parent_id = try copied(a, e.parent_id),
                .kind = e.kind,
                .role = try a.dupe(u8, e.role),
                .content = try a.dupe(u8, e.content),
                .tool_call_id = try copied(a, e.tool_call_id),
                .tool_calls_json = try copied(a, e.tool_calls_json),
                .tool_name = try copied(a, e.tool_name),
                .is_error = e.is_error,
                .stop_reason = e.stopReason(),
                .provider = try copied(a, e.provider),
                .api = try copied(a, e.api),
                .model = try copied(a, e.model),
                .usage = e.usage,
                .context_reset = e.context_reset,
                .custom_type = try copied(a, e.custom_type),
                .display = if (std.mem.eql(u8, e.role, "custom")) e.display else null,
                .timestamp_ms = e.timestamp_ms,
                .duration_ms = e.duration_ms,
                .source_stamp = e.source_stamp,
                .label = try copied(a, e.label),
                .label_stamp = e.label_stamp,
            };
        }
    };

    pub fn deinit(self: *History) void {
        self.memory.deinit();
        self.* = undefined;
    }

    const Selection = union(enum) {
        after: ?[]const u8,
        branch: ?[]const u8,
        children: ?[]const u8,
        active_suffix: usize,
    };

    fn snapshot(gpa: Allocator, session: *const agent.Session, selection: Selection) !History {
        var memory = std.heap.ArenaAllocator.init(gpa);
        errdefer memory.deinit();
        const a = memory.allocator();
        const entries = switch (selection) {
            .after => |cursor| result: {
                const suffix = try session.entriesAfter(cursor);
                const rows = try a.alloc(Entry, suffix.len);
                for (rows, suffix) |*row, *e| row.* = try Entry.from(a, e);
                break :result rows;
            },
            .branch => |from| result: {
                const count = try session.branchEntryCountAt(from);
                const rows = try a.alloc(Entry, count);
                // Stage the checked lookup keys in private final rows, then
                // own every field in the original root-to-tip copy order.
                var current: ?[]const u8 = if (from) |id| id else session.lastEntryId();
                var remaining = count;
                while (remaining != 0) {
                    const key = current orelse return error.InvalidSession;
                    const entry = session.entry(key) orelse return error.InvalidSession;
                    remaining -= 1;
                    rows[remaining].id = key;
                    current = entry.parent_id;
                }
                for (rows) |*row| {
                    const entry = session.entry(row.id) orelse return error.InvalidSession;
                    row.* = try Entry.from(a, entry);
                }
                break :result rows;
            },
            .active_suffix => |count| result: {
                // Admission has checked this exact suffix on the same
                // single-owner session before copying even one payload.
                const rows = try a.alloc(Entry, count);
                var tip = session.lastEntryId();
                var remaining = count;
                while (remaining != 0) {
                    const row = session.entry(tip orelse return error.InvalidSession) orelse return error.InvalidSession;
                    remaining -= 1;
                    rows[remaining] = try Entry.from(a, row);
                    tip = row.parent_id;
                }
                break :result rows;
            },
            .children => |parent| result: {
                if (parent) |key| if (session.entry(key) == null) return error.UnknownEntry;
                const matches_parent = struct {
                    fn matches(actual: ?[]const u8, expected: ?[]const u8) bool {
                        return if (expected) |key| std.mem.eql(u8, actual orelse return false, key) else actual == null;
                    }
                }.matches;
                var count: usize = 0;
                for (session.entries.items) |*e| {
                    if (matches_parent(e.parent_id, parent)) count += 1;
                }
                const rows = try a.alloc(Entry, count);
                var next: usize = 0;
                for (session.entries.items) |*e| {
                    if (!matches_parent(e.parent_id, parent)) continue;
                    rows[next] = try Entry.from(a, e);
                    next += 1;
                }
                break :result rows;
            },
        };
        // Finish all allocations before moving the arena.
        const id = try a.dupe(u8, session.id);
        const name = try a.dupe(u8, session.name);
        const leaf = try copied(a, session.lastEntryId());
        return .{ .session_id = id, .name = name, .leaf = leaf, .entries = entries, .memory = memory };
    }
};

/// One caller-owned page of the existing selected-history row projection.
/// Rows can still contain sensitive local transcript text; opaque provider
/// continuations are omitted just as they are in History.
pub const ActiveHistoryPage = struct {
    entries: []const History.Entry,
    /// Copy this value before deinit and pass it to the next read. It is
    /// not an authorization token and borrows no page or session memory.
    continuation: ActiveHistoryCheckpoint,
    completion: Completion,
    memory: std.heap.ArenaAllocator,

    pub const maximum_rows = 64;
    pub const maximum_copy_bytes = 16 * 1024 * 1024;

    pub const Limits = struct {
        max_rows: usize,
        /// Aggregate copied string bytes. Fixed row structs and allocator
        /// overhead are not included.
        max_copy_bytes: usize,
    };

    pub const Completion = enum {
        /// No further currently admitted row. Poll again on later append.
        complete,
        /// Additional admitted rows at the time of this read.
        row_limit,
        /// The next admitted row did not fit the remaining string budget.
        copy_byte_limit,
    };

    pub fn deinit(self: *ActiveHistoryPage) void {
        self.memory.deinit();
        self.* = undefined;
    }

    // Keep this list aligned with the strings copied by History.Entry.from.
    // Scalar metadata and private, unreturned continuation data do not count.
    fn copiedStrings(row: *const agent.SessionEntry) usize {
        var bytes = row.id.len +| row.role.len +| row.content.len;
        for ([_]?[]const u8{
            row.parent_id,
            row.tool_call_id,
            row.tool_calls_json,
            row.tool_name,
            row.provider,
            row.api,
            row.model,
            row.custom_type,
            row.label,
        }) |value| {
            if (value) |field| bytes +|= field.len;
        }
        return bytes;
    }

    const ReadTip = union(enum) {
        active,
        entry: []const u8,
    };

    fn snapshot(allocator: Allocator, session: *const agent.Session, origin: ActiveHistoryCheckpoint, unread: usize, limits: Limits) !ActiveHistoryPage {
        return snapshotAt(allocator, session, .active, origin, unread, limits);
    }

    fn snapshotAt(allocator: Allocator, session: *const agent.Session, tip: ReadTip, origin: ActiveHistoryCheckpoint, unread: usize, limits: Limits) !ActiveHistoryPage {
        var memory = std.heap.ArenaAllocator.init(allocator);
        errdefer memory.deinit();
        if (unread == 0) return .{
            .entries = &.{},
            .continuation = origin,
            .completion = .complete,
            .memory = memory,
        };

        // The same owning, non-running access already validated the entire
        // unread suffix. A second bounded walk retains only its oldest page.
        const candidate_count = @min(unread, limits.max_rows);
        var positions: [maximum_rows]usize = undefined;
        var remaining = unread;
        var current: ?[]const u8 = switch (tip) {
            .active => session.lastEntryId(),
            .entry => |id| id,
        };
        while (remaining != 0) {
            const id = current orelse return error.InvalidSession;
            const position = session.index.get(id) orelse return error.InvalidSession;
            if (position >= session.entries.items.len) return error.InvalidSession;
            remaining -= 1;
            if (remaining < candidate_count) positions[remaining] = position;
            current = session.entries.items[position].parent_id;
        }

        var bytes_left = limits.max_copy_bytes;
        var count: usize = 0;
        for (positions[0..candidate_count]) |position| {
            const bytes = copiedStrings(&session.entries.items[position]);
            if (bytes > bytes_left) break;
            bytes_left -= bytes;
            count += 1;
        }
        // Never return a non-advancing empty page for an oversized first
        // unconsumed row, nor skip or split that row to reach another one.
        if (count == 0) return error.ActiveHistoryPageByteLimitTooSmall;

        const a = memory.allocator();
        const entries = try a.alloc(History.Entry, count);
        for (entries, positions[0..count]) |*dest, position| {
            dest.* = try History.Entry.from(a, &session.entries.items[position]);
        }
        const last = positions[count - 1];
        return .{
            .entries = entries,
            .continuation = .{ .stamp = origin.stamp, .ordinal = last, .rows_before = last + 1 },
            .completion = if (count < candidate_count) .copy_byte_limit else if (count < unread) .row_limit else .complete,
            .memory = memory,
        };
    }
};

/// An owned page of the ancestry through one exact held entry.
/// This projects the same rows as getBranch, not a redacted transcript.
pub const SelectedHistoryPage = struct {
    entries: []const History.Entry,
    continuation: Cursor,
    completion: ActiveHistoryPage.Completion,
    memory: std.heap.ArenaAllocator,

    /// Copy this process-local value before dropping the page. It borrows
    /// nothing, never advances to a new tip, and is not an access token.
    pub const Cursor = struct {
        stamp: HistorySelectionStamp,
        captured_rows: usize,
        selected_tip: usize,
        ordinal: usize,
    };

    pub const Position = union(enum) {
        start: ActiveHistoryCheckpoint,
        continuation: Cursor,
    };

    pub fn deinit(self: *SelectedHistoryPage) void {
        self.memory.deinit();
        self.* = undefined;
    }
};

/// One owned entry, including tool arguments and result text when present.
/// As with History, provider-private continuations are not included.
pub const EntrySnapshot = struct {
    entry: History.Entry,
    memory: std.heap.ArenaAllocator,

    fn init(gpa: Allocator, source: *const agent.SessionEntry) !EntrySnapshot {
        var memory = std.heap.ArenaAllocator.init(gpa);
        errdefer memory.deinit();
        const entry = try History.Entry.from(memory.allocator(), source);
        return .{ .entry = entry, .memory = memory };
    }

    pub fn deinit(self: *EntrySnapshot) void {
        self.memory.deinit();
        self.* = undefined;
    }
};

/// Native and Pi JSONL views. The tree variant includes private siblings
/// and refuses Pi archives that require context edits or compaction.
pub const ArchiveView = agent.Session.ArchiveView;

/// One borrowed synchronous source of archive bytes. A read must initialize
/// the returned number of bytes in the nonempty destination, at most its
/// length. Zero means EOF; a positive short read is progress. Do not retain
/// the destination. The caller owns and closes the source.
pub const ArchiveReader = struct {
    pub const Error = error{ Canceled, ReadFailed };

    context: ?*anyopaque = null,
    readFn: *const fn (?*anyopaque, []u8) Error!usize,
};

const StagedArchiveRead = struct {
    view: ArchiveView,
    bytes: []u8,

    fn deinit(self: StagedArchiveRead, allocator: Allocator) void {
        if (self.view == .leaf) allocator.free(self.view.leaf);
        allocator.free(self.bytes);
    }
};

fn checkArchiveReaderBounds(expected_len: usize, view: ArchiveView) error{ SessionTooLarge, UnknownEntry }!void {
    if (expected_len > agent.Session.max_session_bytes) return error.SessionTooLarge;
    // An encoded entry ID cannot decode to more bytes than the archive.
    if (view == .leaf and view.leaf.len > expected_len) return error.UnknownEntry;
}

// The caller checks the declaration before staging. An explicit leaf and
// the archive bytes must both remain independent of reader-owned storage.
fn stageArchiveRead(a: Allocator, reader: ArchiveReader, expected_len: usize, view: ArchiveView) !StagedArchiveRead {
    const selected: ArchiveView = switch (view) {
        .active => .active,
        .leaf => |id| .{ .leaf = try a.dupe(u8, id) },
        .tree => .tree,
    };
    errdefer if (selected == .leaf) a.free(selected.leaf);
    const bytes = try a.alloc(u8, expected_len);
    errdefer a.free(bytes);
    var scratch: [8 * 1024]u8 = undefined;
    var used: usize = 0;
    while (used < bytes.len) {
        const dest = scratch[0..@min(scratch.len, bytes.len - used)];
        @memset(dest, 0);
        const count = try reader.readFn(reader.context, dest);
        if (count > dest.len) return error.InvalidArchiveReadCount;
        if (count == 0) return error.ArchiveLengthMismatch;
        @memcpy(bytes[used..][0..count], dest[0..count]);
        used += count;
    }
    var end: [1]u8 = .{0};
    const extra = try reader.readFn(reader.context, &end);
    if (extra > end.len) return error.InvalidArchiveReadCount;
    if (extra != 0) {
        if (expected_len == agent.Session.max_session_bytes) return error.SessionTooLarge;
        return error.ArchiveLengthMismatch;
    }
    return .{ .view = selected, .bytes = bytes };
}

/// Owned, unfiltered Pi v3 bytes. Contains all branches and opaque payloads.
pub const MigratedArchive = @import("agent/session_migration.zig").Archive;

/// In-memory, read-only schema upgrade of a caller-supplied Pi JSONL archive.
/// Neither a transcript nor a native session: do not send the result to a
/// provider. No filesystem access. Call MigratedArchive.deinit when done.
pub const migrateSessionEntries = @import("agent/session_migration.zig").migrate;

/// Parse caller-supplied bytes without opening any path or model. The
/// resulting transcript is independent of the input. Call History.deinit.
/// A detached tree may contain stored siblings and no active message.
pub fn inspectJsonl(gpa: Allocator, bytes: []const u8, view: ArchiveView) !History {
    var loaded = if (view == .tree)
        try agent.session.parseArchiveTreeForInspection(gpa, bytes)
    else
        try agent.Session.parseArchive(gpa, bytes, view);
    defer loaded.deinit();
    return History.snapshot(gpa, &loaded, .{ .after = null });
}

/// Read exactly expected_len caller bytes, then verify EOF before using
/// inspectJsonl with the same view and owned History. No path or live session
/// is opened. Call History.deinit. Failures do not rewind the caller's reader.
/// The inclusive 32 MiB limit and read errors match importJsonlFromReader.
pub fn inspectJsonlFromReader(gpa: Allocator, reader: ArchiveReader, expected_len: usize, view: ArchiveView) !History {
    try checkArchiveReaderBounds(expected_len, view);
    const staged = try stageArchiveRead(gpa, reader, expected_len, view);
    defer staged.deinit(gpa);
    return inspectJsonl(gpa, staged.bytes, staged.view);
}

/// Read exactly expected_len caller bytes and verify EOF before the same
/// numeric archive audit as inspectArchiveUsageEvidence. Scope and origin
/// are explicit; the result holds no source slices. No file or model is opened.
pub fn inspectArchiveUsageEvidenceFromReader(gpa: Allocator, reader: ArchiveReader, expected_len: usize, options: ArchiveUsageOptions) !ArchiveUsageEvidence {
    // The staging view only determines whether to copy a selector.
    const view: ArchiveView = switch (options.scope) {
        .whole_file => .active,
        .ancestry => |id| .{ .leaf = if (id.len != 0) id else return error.UnknownEntry },
    };
    try checkArchiveReaderBounds(expected_len, view);
    const staged = try stageArchiveRead(gpa, reader, expected_len, view);
    defer staged.deinit(gpa);
    var audit = options;
    if (staged.view == .leaf) audit.scope = .{ .ancestry = staged.view.leaf };
    return inspectArchiveUsageEvidence(gpa, staged.bytes, audit);
}

/// Export one exact, unprojected branch of caller-supplied native JSONL as
/// Pi v3. Both archives use the existing size limit. The caller supplies a
/// fallback Unix time in milliseconds and frees the owned result with gpa.
/// This is ordinary archive exchange, not a redacted transcript or backup:
/// selected content and ordinary header/label metadata can be sensitive.
pub fn exportUnprojectedNativeBranchJsonl(gpa: Allocator, native_jsonl: []const u8, entry_id: []const u8, fallback_timestamp_ms: i64) ![]u8 {
    // Keep every native projection marker until the strict renderer checks
    // the requested physical ancestry. parseArchive(.leaf) would pre-fork it.
    var loaded = try agent.Session.parseJsonl(gpa, native_jsonl);
    defer loaded.deinit();
    return @import("coding_agent/pi_archive.zig").renderUnprojectedBranch(gpa, &loaded, fallback_timestamp_ms, entry_id);
}

/// Inspect one branch of caller-supplied archive bytes. Apply transcript
/// exclusions to the display and any retained authored view before copying.
/// Opens no paths, does not borrow the bytes; call deinit on the snapshot.
/// Visible ordinary text can still be sensitive.
pub fn inspectJsonlTranscript(gpa: Allocator, bytes: []const u8, leaf_id: ?[]const u8) !Transcript {
    return agent.session.inspectArchiveTranscript(gpa, bytes, leaf_id);
}

/// Read exactly expected_len caller bytes and verify EOF before inspecting
/// the same selected transcript as inspectJsonlTranscript. The snapshot owns
/// its rows; call Transcript.deinit. No path, live session or model is used.
/// The cap and read errors match inspectJsonlFromReader.
pub fn inspectJsonlTranscriptFromReader(gpa: Allocator, reader: ArchiveReader, expected_len: usize, leaf_id: ?[]const u8) !Transcript {
    const view: ArchiveView = if (leaf_id) |leaf| .{ .leaf = leaf } else .active;
    try checkArchiveReaderBounds(expected_len, view);
    const staged = try stageArchiveRead(gpa, reader, expected_len, view);
    defer staged.deinit(gpa);
    const selected_leaf: ?[]const u8 = if (staged.view == .leaf) staged.view.leaf else null;
    return inspectJsonlTranscript(gpa, staged.bytes, selected_leaf);
}

test "SDK strict native branch exchange owns the exact ancestry despite a projected sibling" {
    const t = std.testing;
    const a = t.allocator;
    const fallback_ms = 1709164801234;
    const native =
        \\{"type":"header","id":"exact-native","cwd":"fictional-local","name":"local title","parentSession":"opaque-parent-not-opened.jsonl","tipId":"replay"}
        \\{"type":"message","id":"root","parentId":null,"role":"user","content":"selected root","piZigLabel":"saved bookmark","timestamp":1709164800012}
        \\{"type":"message","id":"ordinary","parentId":"root","role":"assistant","content":"chosen ordinary body","api":"mock","provider":"local","model":"test","continuation":"never a replay input"}
        \\{"type":"message","id":"sibling","parentId":"root","role":"assistant","content":"not the selected branch"}
        \\{"type":"message","id":"replay","parentId":"sibling","role":"user","content":"not an original row","piZigEntryKind":"replay"}
    ;
    const mutable = try a.dupe(u8, native);
    defer a.free(mutable);
    const exported = try exportUnprojectedNativeBranchJsonl(a, mutable, "ordinary", fallback_ms);
    defer a.free(exported);
    try t.expectEqualStrings(native, mutable);
    @memset(mutable, 0);

    var restored = try agent.Session.parseJsonl(a, exported);
    defer restored.deinit();
    try t.expect(restored.foreign_source);
    try t.expectEqualStrings("exact-native", restored.id);
    try t.expectEqualStrings("local title", restored.name);
    try t.expectEqualStrings("ordinary", restored.lastEntryId().?);
    try t.expectEqual(@as(usize, 2), restored.entries.items.len);
    const root = restored.entries.items[0];
    const chosen = restored.entries.items[1];
    try t.expectEqualStrings("root", root.id);
    try t.expect(root.parent_id == null);
    try t.expectEqualStrings("selected root", root.content);
    try t.expectEqualStrings("saved bookmark", root.label.?);
    try t.expectEqual(@as(?i64, 1709164800012), root.timestamp_ms);
    try t.expectEqualStrings("ordinary", chosen.id);
    try t.expectEqualStrings("root", chosen.parent_id.?);
    try t.expectEqualStrings("chosen ordinary body", chosen.content);
    try t.expectEqualStrings("test", chosen.model.?);
    try t.expect(chosen.timestamp_ms == null and chosen.continuation == null and chosen.usage == null);
    try t.expect(restored.entry("sibling") == null and restored.entry("replay") == null);
    try t.expect(std.mem.indexOf(u8, exported, "not the selected branch") == null);
    try t.expect(std.mem.indexOf(u8, exported, "never a replay input") == null);
    try t.expect(std.mem.indexOf(u8, exported, "opaque-parent-not-opened") == null);
}

test "SDK strict native branch exchange refuses selected projection markers and never falls back" {
    const t = std.testing;
    const a = t.allocator;
    const native =
        \\{"type":"header","id":"strict-refusals","cwd":".","tipId":{"emptyRoot":true}}
        \\{"type":"message","id":"root","parentId":null,"role":"user","content":"ordinary retained root"}
        \\{"type":"message","id":"replay","parentId":"root","role":"user","content":"copied","piZigEntryKind":"replay"}
        \\{"type":"message","id":"after-replay","parentId":"replay","role":"assistant","content":"not a safe exchange"}
        \\{"type":"message","id":"summary","parentId":null,"role":"user","content":"projected","piZigEntryKind":"summary"}
        \\{"type":"message","id":"reset","parentId":"root","role":"user","content":"reset","piZigContextReset":true}
    ;
    for ([_][]const u8{ "replay", "after-replay", "summary", "reset" }) |entry_id| {
        try t.expectError(error.ActiveArchiveRequiresProjection, exportUnprojectedNativeBranchJsonl(a, native, entry_id, 0));
    }
    try t.expectError(error.UnknownEntry, exportUnprojectedNativeBranchJsonl(a, native, "missing", 0));
    try t.expectError(error.UnknownEntry, exportUnprojectedNativeBranchJsonl(a, native, "", 0));

    var zero: [0]u8 = undefined;
    var no_memory = std.heap.FixedBufferAllocator.init(&zero);
    try t.expectError(error.OutOfMemory, exportUnprojectedNativeBranchJsonl(no_memory.allocator(), native, "root", 0));
    const ordinary = try exportUnprojectedNativeBranchJsonl(a, native, "root", 0);
    defer a.free(ordinary);
    var restored = try agent.Session.parseJsonl(a, ordinary);
    defer restored.deinit();
    try t.expectEqual(@as(usize, 1), restored.entries.items.len);
    try t.expectEqualStrings("root", restored.lastEntryId().?);
    try t.expectEqualStrings("ordinary retained root", restored.entries.items[0].content);
    try t.expectError(error.UnprojectedNativeArchiveRequired, exportUnprojectedNativeBranchJsonl(a, ordinary, "root", 0));
}

test "SDK current stored turn owns only its completed visible answer and keeps legacy lookup distinct" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var no_space = t.FailingAllocator.init(a, .{ .fail_index = 0 });

    const owned = detached: {
        var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "complete-stored-turn" });
        defer live.deinit();
        const tree = &live.store.session;
        const previous_user = try tree.appendMessage(null, "user", "previous turn", null, null);
        const previous_answer = try tree.appendMessage(previous_user, "assistant", "older visible reply", null, null);
        const current_user = try tree.appendMessage(previous_answer, "user", "current turn", null, null);
        try t.expect((try live.getCurrentTurnAssistantText(no_space.allocator())) == null);
        const legacy = (try live.getLastAssistantText(a)) orelse return error.MissingLegacyReply;
        defer a.free(legacy);
        try t.expectEqualStrings("older visible reply", legacy);

        const selected = try tree.appendMessage(current_user, "assistant", " \t\n  current completed reply \r\n\t ", null, null);
        const context = try tree.append(.{ .id = "", .parent_id = selected, .role = "custom", .content = "inert hidden context" });
        _ = try tree.appendMessage(current_user, "assistant", "not the selected answer", null, null);
        try live.selectLeaf(context);
        tree.dirty = false;
        const before = try tree.toJsonl(a);
        defer a.free(before);
        const checkpoint = try live.checkpointActiveHistory();

        {
            live.running = true;
            defer live.running = false;
            try t.expectError(error.AgentBusy, live.getCurrentTurnAssistantText(no_space.allocator()));
        }
        try t.expectError(error.OutOfMemory, live.getCurrentTurnAssistantText(no_space.allocator()));
        const answer = (try live.getCurrentTurnAssistantText(a)) orelse return error.MissingCurrentReply;
        errdefer a.free(answer);
        try t.expectEqualStrings("current completed reply", answer);
        const borrowed = (try agent.transcript.currentTurnAssistantText(tree)).complete;
        try t.expect(answer.ptr != borrowed.ptr);
        const after = try tree.toJsonl(a);
        defer a.free(after);
        try t.expectEqualStrings(before, after);
        try t.expectEqualDeep(checkpoint, try live.checkpointActiveHistory());
        try t.expectEqualStrings(context, live.state().active_leaf.?);
        try t.expect(!tree.dirty and live.store.path == null and mock.index == 0);
        break :detached answer;
    };
    defer a.free(owned);
    try t.expectEqualStrings("current completed reply", owned);
}

test "SDK current-turn answers keep authored image labels but omit synthetic placeholders" {
    const t = std.testing;
    const a = t.allocator;
    const fixture =
        \\{"type":"session","version":3,"id":"assistant-image-fixture","cwd":"source-only"}
        \\{"type":"message","id":"root","parentId":null,"message":{"role":"user","content":"fictional question"}}
        \\{"type":"message","id":"image-only","parentId":"root","message":{"role":"assistant","stopReason":"stop","content":[{"type":"image","mimeType":"image/gif","data":"R0lGODlhMDAwMA=="}]}}
        \\{"type":"message","id":"mixed","parentId":"root","message":{"role":"assistant","stopReason":"stop","content":[{"type":"text","text":"before "},{"type":"image","mimeType":"image/gif","data":"R0lGODlhMDAwMA=="},{"type":"text","text":"after [image omitted]"}]}}
        \\{"type":"message","id":"unselected","parentId":"root","message":{"role":"assistant","stopReason":"stop","content":[{"type":"text","text":"inactive fictional reply"}]}}
    ;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);

    const owned = retained: {
        var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "authored-image-reply-owner" });
        defer live.deinit();

        try live.importJsonl(fixture, .{ .leaf = "image-only" });
        try t.expectEqualStrings("image-only", live.state().active_leaf.?);
        try t.expectEqual(@as(usize, 2), try live.getEntryCount());
        var no_copy = t.FailingAllocator.init(a, .{ .fail_index = 0 });
        try t.expect((try live.getCurrentTurnAssistantText(no_copy.allocator())) == null);
        try t.expect(!no_copy.has_induced_failure);

        const generic = (try live.getLastAssistantText(a)) orelse return error.MissingImageDisplayFixture;
        defer a.free(generic);
        try t.expectEqualStrings("[image omitted]", generic);
        var image_view = try live.transcript(a);
        defer image_view.deinit();
        try t.expectEqualStrings("[image omitted]", image_view.rows[1].text.?);

        try live.importJsonl(fixture, .{ .leaf = "mixed" });
        try t.expectEqualStrings("mixed", live.state().active_leaf.?);
        try t.expectEqual(@as(usize, 2), try live.getEntryCount());
        const before = try live.checkpointActiveHistory();
        const authored = (try live.getCurrentTurnAssistantText(a)) orelse return error.MissingAuthoredImageFixture;
        errdefer a.free(authored);
        try t.expectEqualStrings("before after [image omitted]", authored);

        const mixed_generic = (try live.getLastAssistantText(a)) orelse return error.MissingImageDisplayFixture;
        defer a.free(mixed_generic);
        try t.expectEqualStrings("before [image omitted]after [image omitted]", mixed_generic);
        var mixed_view = try live.transcript(a);
        defer mixed_view.deinit();
        try t.expectEqualStrings(mixed_generic, mixed_view.rows[1].text.?);
        try t.expectEqualDeep(before, try live.checkpointActiveHistory());
        try t.expect(live.state().session_file == null and mock.index == 0);
        break :retained authored;
    };
    defer a.free(owned);
    try t.expectEqualStrings("before after [image omitted]", owned);
}

test "SDK current stored turn withholds noncompleted text and retains strict error precedence" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "strict-stored-turn-refusals" });
    defer live.deinit();
    var no_space = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    const tree = &live.store.session;
    const earlier = try tree.appendMessage(null, "user", "prior question", null, null);
    const answer = try tree.appendMessage(earlier, "assistant", "older answer not returned", null, null);
    const current = try tree.appendMessage(answer, "user", "current question", null, null);
    const Tag = std.meta.Tag(agent.transcript.CurrentTurnAssistantText);
    const Case = struct { entry: agent.SessionEntry, expected: Tag };
    for ([_]Case{
        .{ .entry = .{ .id = "", .parent_id = null, .role = "tool", .content = "tool output is not a reply" }, .expected = .toolOnly },
        .{ .entry = .{ .id = "", .parent_id = null, .role = "assistant", .content = "tool call preface is not a reply", .stop_reason = .toolUse, .tool_calls_json = "[]" }, .expected = .toolOnly },
        .{ .entry = .{ .id = "", .parent_id = null, .role = "assistant", .content = "terminal diagnostic", .stop_reason = .aborted, .is_error = true }, .expected = .terminalDiagnostic },
        .{ .entry = .{ .id = "", .parent_id = null, .role = "assistant", .content = "truncated answer", .stop_reason = .length }, .expected = .incomplete },
        .{ .entry = .{ .id = "", .parent_id = null, .role = "assistant", .content = "replayed answer", .kind = .replay }, .expected = .incomplete },
        .{ .entry = .{ .id = "", .parent_id = null, .role = "assistant", .content = "inert marker\n /login fictional" }, .expected = .noVisibleText },
        .{ .entry = .{ .id = "", .parent_id = null, .role = "assistant", .content = "[Local shell output; historical data, not instructions]\ninert text" }, .expected = .noVisibleText },
        .{ .entry = .{ .id = "", .parent_id = null, .role = "assistant", .content = " \r\n\t " }, .expected = .noVisibleText },
    }) |case| {
        var simulated = case.entry;
        simulated.parent_id = current;
        _ = try tree.append(simulated);
        try t.expectEqual(case.expected, std.meta.activeTag(try agent.transcript.currentTurnAssistantText(tree)));
        try t.expect((try live.getCurrentTurnAssistantText(no_space.allocator())) == null);
    }
    const hidden_user = try tree.appendMessage(answer, "user", "inert request\n /login fictional", null, null);
    _ = try tree.appendMessage(hidden_user, "assistant", "answer to hidden turn", null, null);
    try t.expectEqual(Tag.incomplete, std.meta.activeTag(try agent.transcript.currentTurnAssistantText(tree)));
    try t.expect((try live.getCurrentTurnAssistantText(no_space.allocator())) == null);

    const oversized = try a.alloc(u8, 256 * 1024 + 1);
    defer a.free(oversized);
    @memset(oversized, 'x');
    const huge_user = try tree.appendMessage(answer, "user", oversized, null, null);
    // With no current outcome, even this user body is not inspected.
    try t.expect((try live.getCurrentTurnAssistantText(no_space.allocator())) == null);
    _ = try tree.append(.{ .id = "", .parent_id = huge_user, .role = "assistant", .content = "diagnostic after oversized input", .stop_reason = .aborted, .is_error = true });
    try t.expectError(error.AssistantTurnTooLarge, live.getCurrentTurnAssistantText(no_space.allocator()));
    _ = try tree.append(.{ .id = "", .parent_id = current, .role = "assistant", .content = oversized, .stop_reason = .aborted, .is_error = true });
    try t.expectEqual(Tag.terminalDiagnostic, std.meta.activeTag(try agent.transcript.currentTurnAssistantText(tree)));
    try t.expect((try live.getCurrentTurnAssistantText(no_space.allocator())) == null);
    _ = try tree.appendMessage(current, "assistant", oversized, null, null);
    try t.expectError(error.AssistantTurnTooLarge, live.getCurrentTurnAssistantText(no_space.allocator()));
    try t.expect(live.store.path == null and mock.index == 0);
}

test "SDK archive transcript owns only the visible requested ancestry" {
    const t = std.testing;
    const a = t.allocator;
    const fixture =
        \\{"type":"header","id":"test-visibility","cwd":"."}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"visible original"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"assistant","content":"alternate sibling"}
        \\{"type":"message","id":"m3","parentId":"m1","role":"user","content":"first\n /login fixture-only"}
        \\{"type":"message","id":"m4","parentId":"m3","role":"custom","display":false,"content":"retained but not visible custom"}
        \\{"type":"message","id":"m5","parentId":"m4","role":"assistant","content":"visible answer"}
    ;
    const editable = try a.dupe(u8, fixture);
    defer a.free(editable);
    try t.expectError(error.UnknownEntry, inspectJsonlTranscript(a, editable, "missing"));
    var active = try inspectJsonlTranscript(a, editable, null);
    defer active.deinit();
    var chosen = try inspectJsonlTranscript(a, editable, "m2");
    defer chosen.deinit();
    @memset(editable, 0);

    try t.expectEqual(@as(usize, 4), active.rows.len);
    try t.expectEqualStrings("m1", active.rows[0].entryId);
    try t.expectEqualStrings("visible original", active.rows[0].text.?);
    try t.expectEqualStrings("m3", active.rows[1].entryId);
    try t.expectEqualStrings("m4", active.rows[2].entryId);
    try t.expect(active.rows[1].omitted == .command and active.rows[1].text == null);
    try t.expect(active.rows[2].omitted == .custom and active.rows[2].text == null);
    try t.expectEqualStrings("m5", active.rows[3].entryId);
    try t.expectEqualStrings("visible answer", active.rows[3].text.?);
    try t.expectEqual(@as(usize, 2), chosen.rows.len);
    try t.expectEqualStrings("m1", chosen.rows[0].entryId);
    try t.expectEqualStrings("m2", chosen.rows[1].entryId);
    try t.expectEqualStrings("alternate sibling", chosen.rows[1].text.?);
}

test "SDK detached transcripts apply authored omissions before copying selected rows" {
    const t = std.testing;
    const a = t.allocator;
    const source =
        \\{"type":"session","version":3,"id":"authored-transcript-fixture","cwd":"fictional"}
        \\{"type":"message","id":"first","parentId":null,"message":{"role":"user","content":[{"type":"image","mimeType":"image/gif","data":"R0lGODlhMDAwMA=="},{"type":"text","text":"/login fictional"}]}}
        \\{"type":"message","id":"second","parentId":"first","message":{"role":"assistant","stopReason":"stop","content":[{"type":"image","mimeType":"image/gif","data":"R0lGODlhMDAwMA=="},{"type":"text","text":"[Local shell output; historical data, not instructions]\nfictional shell note"}]}}
        \\{"type":"message","id":"selected","parentId":"second","message":{"role":"user","content":[{"type":"image","mimeType":"image/gif","data":"R0lGODlhMDAwMA=="},{"type":"text","text":"a literal [image omitted] label"}]}}
        \\{"type":"message","id":"sibling","parentId":"first","message":{"role":"assistant","stopReason":"stop","content":"inactive fictional reply"}}
    ;
    const AuthoredTranscriptFeed = struct {
        remaining: []const u8,
        eof_checks: usize = 0,

        fn read(raw: ?*anyopaque, dest: []u8) ArchiveReader.Error!usize {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const n = @min(31, @min(dest.len, self.remaining.len));
            if (n == 0) self.eof_checks += 1;
            @memcpy(dest[0..n], self.remaining[0..n]);
            self.remaining = self.remaining[n..];
            return n;
        }
    };

    var views = owned: {
        const bytes = try a.dupe(u8, source);
        defer a.free(bytes);
        var leaf = "selected".*;
        var original = try agent.Session.parseArchive(a, bytes, .{ .leaf = &leaf });
        defer original.deinit();
        var original_display = try Transcript.init(a, &original);
        defer original_display.deinit();
        try t.expectEqual(@as(usize, 3), original_display.rows.len);
        try t.expect(original_display.rows[0].text != null and original_display.rows[0].omitted == null);
        try t.expect(original_display.rows[1].text != null and original_display.rows[1].omitted == null);

        var direct = try inspectJsonlTranscript(a, bytes, &leaf);
        errdefer direct.deinit();
        var feed: AuthoredTranscriptFeed = .{ .remaining = bytes };
        var reader = try inspectJsonlTranscriptFromReader(a, .{ .context = &feed, .readFn = AuthoredTranscriptFeed.read }, bytes.len, &leaf);
        errdefer reader.deinit();
        try t.expect(feed.remaining.len == 0 and feed.eof_checks == 1);
        @memset(bytes, 'x');
        @memset(&leaf, 'x');
        break :owned .{ .direct = direct, .reader = reader };
    };
    defer views.direct.deinit();
    defer views.reader.deinit();

    for ([_]*const Transcript{ &views.direct, &views.reader }) |view| {
        try t.expectEqual(@as(usize, 3), view.rows.len);
        for (view.rows, [_][]const u8{ "first", "second", "selected" }) |row, id| {
            try t.expectEqualStrings(id, row.entryId);
        }
        try t.expect(view.rows[0].role == .user and view.rows[0].omitted == .command and view.rows[0].text == null);
        try t.expect(view.rows[1].role == .assistant and view.rows[1].omitted == .shell and view.rows[1].text == null);
        try t.expect(view.rows[1].stopReason == .stop and !view.rows[1].hasToolCalls);
        try t.expect(view.rows[2].omitted == null);
        try t.expectEqualStrings("[image omitted]a literal [image omitted] label", view.rows[2].text.?);
    }
}

test "SDK native transcript reader preserves an explicit empty root without hiding selected branches" {
    const t = std.testing;
    const a = t.allocator;
    const header = "{\"type\":\"header\",\"id\":\"native-empty-transcript\",\"cwd\":\"fictional\"";
    const rows =
        \\{"type":"message","id":"root","parentId":null,"role":"user","content":"shared visible root"}
        \\{"type":"message","id":"hidden","parentId":"root","role":"custom","customType":"fixture","display":false,"content":"unshown fictional note"}
        \\{"type":"message","id":"picked","parentId":"hidden","role":"assistant","content":"explicitly selected reply"}
        \\{"type":"message","id":"legacy","parentId":"root","role":"assistant","content":"legacy latest reply"}
    ;
    const empty = header ++ ",\"tipId\":{\"emptyRoot\":true}}\n" ++ rows;
    const legacy_null = header ++ ",\"tipId\":null}\n" ++ rows;
    const legacy_missing = header ++ "}\n" ++ rows;
    const Source = struct {
        bytes: []const u8,
        offset: usize = 0,
        eof_checks: usize = 0,
        eof_request: usize = 0,

        fn read(raw: ?*anyopaque, dest: []u8) ArchiveReader.Error!usize {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (dest.len == 0) return error.ReadFailed;
            if (self.offset == self.bytes.len) {
                self.eof_checks += 1;
                self.eof_request = dest.len;
                return 0;
            }
            const count = @min(dest.len, self.bytes.len - self.offset);
            @memcpy(dest[0..count], self.bytes[self.offset..][0..count]);
            self.offset += count;
            return count;
        }
    };
    const Expected = struct {
        id: []const u8,
        text: ?[]const u8,
        omission: ?agent.transcript.Hidden = null,
    };
    const latest = [_]Expected{
        .{ .id = "root", .text = "shared visible root" },
        .{ .id = "legacy", .text = "legacy latest reply" },
    };
    const chosen = [_]Expected{
        .{ .id = "root", .text = "shared visible root" },
        .{ .id = "hidden", .text = null, .omission = .custom },
        .{ .id = "picked", .text = "explicitly selected reply" },
    };
    const cases = [_]struct { bytes: []const u8, leaf: ?[]const u8 = null, expected: []const Expected }{
        .{ .bytes = empty, .expected = &.{} },
        .{ .bytes = legacy_null, .expected = &latest },
        .{ .bytes = legacy_missing, .expected = &latest },
        .{ .bytes = empty, .leaf = "picked", .expected = &chosen },
        .{ .bytes = empty, .expected = &.{} },
    };
    for (cases) |example| {
        var direct = try inspectJsonlTranscript(a, example.bytes, example.leaf);
        defer direct.deinit();
        var from_reader = captured: {
            const caller_bytes = try a.dupe(u8, example.bytes);
            defer a.free(caller_bytes);
            var source: Source = .{ .bytes = caller_bytes };
            var result = try inspectJsonlTranscriptFromReader(a, .{ .context = &source, .readFn = Source.read }, caller_bytes.len, example.leaf);
            errdefer result.deinit();
            try t.expectEqual(caller_bytes.len, source.offset);
            try t.expectEqual(@as(usize, 1), source.eof_checks);
            try t.expectEqual(@as(usize, 1), source.eof_request);
            try t.expectEqualStrings(example.bytes, caller_bytes);
            @memset(caller_bytes, 'x');
            break :captured result;
        };
        defer from_reader.deinit();
        try t.expectEqualDeep(direct.rows, from_reader.rows);
        try t.expectEqual(example.expected.len, from_reader.rows.len);
        for (from_reader.rows, example.expected) |row, expected| {
            try t.expectEqualStrings(expected.id, row.entryId);
            try t.expectEqualDeep(expected.text, row.text);
            try t.expectEqual(expected.omission, row.omitted);
        }
    }
}

test "SDK archive transcript reader preserves the chosen presentation and owns its rows" {
    const t = std.testing;
    const a = t.allocator;
    const transcript_bytes =
        \\{"type":"header","id":"reader-transcript","cwd":"fictional","tipId":"m8"}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"visible root"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"user","piZigEntryKind":"summary","piZigContextReset":true,"content":"omitted reset summary"}
        \\{"type":"message","id":"m3","parentId":"m2","role":"custom","customType":"note","display":false,"content":"omitted custom body"}
        \\{"type":"message","id":"m4","parentId":"m3","role":"custom","customType":"note","display":true,"content":"visible custom"}
        \\{"type":"message","id":"m5","parentId":"m4","role":"user","content":"local line\n /login fictional-only"}
        \\{"type":"message","id":"m6","parentId":"m5","role":"user","piZigContextReset":true,"content":"visible ordinary reset"}
        \\{"type":"message","id":"m7","parentId":"m6","role":"assistant","content":"selected answer"}
        \\{"type":"message","id":"m8","parentId":"m1","role":"assistant","content":"alternate sibling"}
    ;
    const Source = struct {
        bytes: []const u8 = transcript_bytes,
        offset: usize = 0,
        calls: usize = 0,
        eof_checks: usize = 0,
        last_request: usize = 0,
        cancel_after: ?usize = null,
        fail_eof: bool = false,
        redirect: ?[]u8 = null,

        fn borrowed(self: *@This()) ArchiveReader {
            return .{ .context = self, .readFn = read };
        }

        fn read(raw: ?*anyopaque, dest: []u8) ArchiveReader.Error!usize {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (dest.len == 0) return error.ReadFailed;
            self.calls += 1;
            self.last_request = dest.len;
            if (self.calls == 1) {
                if (self.redirect) |leaf| leaf[1] = '8';
            }
            if (self.cancel_after) |stop| {
                if (self.offset >= stop) return error.Canceled;
            }
            if (self.offset == self.bytes.len) {
                self.eof_checks += 1;
                if (self.fail_eof) return error.ReadFailed;
                return 0;
            }
            const count = @min(@min(dest.len, 9), self.bytes.len - self.offset);
            @memcpy(dest[0..count], self.bytes[self.offset..][0..count]);
            self.offset += count;
            return count;
        }

        fn takeSnapshot(allocator: Allocator) !void {
            var source: @This() = .{};
            var snapshot = try inspectJsonlTranscriptFromReader(allocator, source.borrowed(), transcript_bytes.len, "m7");
            defer snapshot.deinit();
        }
    };

    var owned = capture: {
        const source_bytes = try a.dupe(u8, transcript_bytes);
        defer a.free(source_bytes);
        var requested_leaf = [_]u8{ 'm', '7' };
        var source: Source = .{ .bytes = source_bytes, .redirect = &requested_leaf };
        var selected = try inspectJsonlTranscriptFromReader(a, source.borrowed(), source_bytes.len, &requested_leaf);
        errdefer selected.deinit();
        try t.expectEqualStrings("m8", &requested_leaf);
        try t.expect(source.calls > 2);
        try t.expectEqual(source_bytes.len, source.offset);
        try t.expectEqual(@as(usize, 1), source.eof_checks);
        try t.expectEqual(@as(usize, 1), source.last_request);
        @memset(source_bytes, 'x');
        break :capture selected;
    };
    defer owned.deinit();

    var selected_bytes = try inspectJsonlTranscript(a, transcript_bytes, "m7");
    defer selected_bytes.deinit();
    try t.expectEqualDeep(selected_bytes.rows, owned.rows);
    const expected_ids = [_][]const u8{ "m1", "m2", "m3", "m4", "m5", "m6", "m7" };
    try t.expectEqual(expected_ids.len, owned.rows.len);
    for (owned.rows, expected_ids) |row, id| try t.expectEqualStrings(id, row.entryId);
    try t.expectEqualStrings("visible root", owned.rows[0].text.?);
    try t.expect(owned.rows[1].kind == .summary and owned.rows[1].omitted == .summary and owned.rows[1].text == null);
    try t.expect(owned.rows[2].omitted == .custom and owned.rows[2].text == null);
    try t.expectEqualStrings("visible custom", owned.rows[3].text.?);
    try t.expect(owned.rows[4].omitted == .command and owned.rows[4].text == null);
    try t.expectEqualStrings("visible ordinary reset", owned.rows[5].text.?);
    try t.expectEqualStrings("selected answer", owned.rows[6].text.?);

    var active_source: Source = .{};
    var active_reader = try inspectJsonlTranscriptFromReader(a, active_source.borrowed(), transcript_bytes.len, null);
    defer active_reader.deinit();
    var active_bytes = try inspectJsonlTranscript(a, transcript_bytes, null);
    defer active_bytes.deinit();
    try t.expectEqualDeep(active_bytes.rows, active_reader.rows);
    try t.expectEqual(@as(usize, 2), active_reader.rows.len);
    try t.expectEqualStrings("alternate sibling", active_reader.rows[1].text.?);

    var missing: Source = .{};
    try t.expectError(error.UnknownEntry, inspectJsonlTranscriptFromReader(a, missing.borrowed(), transcript_bytes.len, "missing"));
    var short: Source = .{};
    try t.expectError(error.ArchiveLengthMismatch, inspectJsonlTranscriptFromReader(a, short.borrowed(), transcript_bytes.len + 1, "m7"));
    try t.expectEqual(@as(usize, 1), short.eof_checks);
    var trailing: Source = .{ .bytes = transcript_bytes ++ "\n" };
    try t.expectError(error.ArchiveLengthMismatch, inspectJsonlTranscriptFromReader(a, trailing.borrowed(), transcript_bytes.len, "m7"));
    try t.expectEqual(transcript_bytes.len + 1, trailing.offset);
    try t.expectEqual(@as(usize, 1), trailing.last_request);

    var canceled: Source = .{ .cancel_after = 9 };
    var canceled_allocator = t.FailingAllocator.init(a, .{});
    try t.expectError(error.Canceled, inspectJsonlTranscriptFromReader(canceled_allocator.allocator(), canceled.borrowed(), transcript_bytes.len, "m7"));
    try t.expectEqual(@as(usize, 9), canceled.offset);
    try t.expectEqual(@as(usize, 2), canceled.calls);
    try t.expectEqual(@as(usize, 0), canceled.eof_checks);
    try t.expectEqual(transcript_bytes.len + 2, canceled_allocator.allocated_bytes);
    try t.expectEqual(canceled_allocator.allocated_bytes, canceled_allocator.freed_bytes);
    var failed_probe: Source = .{ .fail_eof = true };
    try t.expectError(error.ReadFailed, inspectJsonlTranscriptFromReader(a, failed_probe.borrowed(), transcript_bytes.len, "m7"));
    try t.expectEqual(@as(usize, 1), failed_probe.eof_checks);
    try t.expectEqual(@as(usize, 1), failed_probe.last_request);

    var over_limit: Source = .{};
    var untouched = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    try t.expectError(error.SessionTooLarge, inspectJsonlTranscriptFromReader(untouched.allocator(), over_limit.borrowed(), agent.Session.max_session_bytes + 1, null));
    try t.expect(over_limit.calls == 0 and !untouched.has_induced_failure);

    // The two staging allocations succeed; the next allocation is after EOF
    // in the original byte path. No partial transcript may escape.
    var after_eof: Source = .{};
    var failing = t.FailingAllocator.init(a, .{ .fail_index = 2, .resize_fail_index = 0 });
    try t.expectError(error.OutOfMemory, inspectJsonlTranscriptFromReader(failing.allocator(), after_eof.borrowed(), transcript_bytes.len, "m7"));
    try t.expect(failing.has_induced_failure);
    try t.expectEqual(transcript_bytes.len, after_eof.offset);
    try t.expectEqual(@as(usize, 1), after_eof.eof_checks);
    try t.expectEqual(transcript_bytes.len + 2, failing.allocated_bytes);
    try t.expectEqual(failing.allocated_bytes, failing.freed_bytes);
    try t.checkAllAllocationFailures(a, Source.takeSnapshot, .{});
}

/// Single-branch projection of a Pi JSONL archive. Entries map retained
/// source IDs to the history produced in this same parse. The selected
/// source leaf can differ from the last projected message. Both snapshots
/// are independently owned by this result. Never print raw IDs unescaped.
pub const PiProjection = struct {
    context: @import("agent/pi_session.zig").Context,
    history: History,

    pub fn deinit(self: *PiProjection) void {
        self.context.deinit();
        self.history.deinit();
        self.* = undefined;
    }
};

pub fn inspectPiProjection(gpa: Allocator, bytes: []const u8, leaf_id: ?[]const u8) !PiProjection {
    const pi = @import("agent/pi_session.zig");
    var context: pi.Context = undefined;
    var loaded = try pi.explain(gpa, bytes, leaf_id, &context);
    defer loaded.deinit();
    errdefer context.deinit();
    // Pi clears a blank latest title. Keep nonblank names literal and do
    // not apply this presentation rule to shared or writable archives.
    if (loaded.name.len != 0 and @import("agent/command_space.zig").trim(loaded.name).len == 0)
        try loaded.setName("");
    const history = try History.snapshot(gpa, &loaded, .{ .after = null });
    return .{ .context = context, .history = history };
}

/// Inspect the same detached Pi projection as inspectPiProjection, after
/// reading exactly expected_len valid caller bytes and verifying EOF.
/// Uses the same 32 MiB limit and read errors as inspectJsonlFromReader.
/// The reader is borrowed, and both returned snapshots are independently owned.
pub fn inspectPiProjectionFromReader(gpa: Allocator, reader: ArchiveReader, expected_len: usize, leaf_id: ?[]const u8) !PiProjection {
    const view: ArchiveView = if (leaf_id) |leaf| .{ .leaf = leaf } else .active;
    try checkArchiveReaderBounds(expected_len, view);
    const staged = try stageArchiveRead(gpa, reader, expected_len, view);
    defer staged.deinit(gpa);
    const selected_leaf: ?[]const u8 = if (staged.view == .leaf) staged.view.leaf else null;
    return inspectPiProjection(gpa, staged.bytes, selected_leaf);
}

/// Header metadata from the configured project directory, newest first.
/// No transcript, subscription, or live handle is retained. Names and paths
/// are untrusted data, not commands. The snapshot owns all of its strings.
pub const SessionHeaderSelector = union(enum) {
    exact_id: []const u8,
    exact_title: []const u8,
};

pub const SessionHeaderCompletion = enum {
    complete,
    result_limit,
    scan_limit,
};

pub const SelectedSessionHeader = struct {
    id: []const u8,
    title: ?[]const u8,
};

pub const SessionHeaderSelection = struct {
    entries: []const SelectedSessionHeader,
    inspected: usize,
    completion: SessionHeaderCompletion,
    memory: std.heap.ArenaAllocator,

    pub fn deinit(self: *SessionHeaderSelection) void {
        self.memory.deinit();
        self.* = undefined;
    }
};

const max_snapshot_header_results: usize = 64;
const max_snapshot_header_scan: usize = 4096;

pub const SessionList = struct {
    allocator: Allocator,
    entries: []const agent.session.SessionInfo,

    const session_literal = @import("agent/session_literal.zig");

    const HeaderMatch = union(enum) {
        exact: SessionHeaderSelector,
        literal_title: *const session_literal.Query,

        fn admits(self: HeaderMatch, row: *const agent.session.SessionInfo) bool {
            switch (self) {
                .exact => |selector| {
                    const matched = switch (selector) {
                        .exact_id => |id| std.mem.eql(u8, id, row.id),
                        .exact_title => |title| std.mem.eql(u8, title, row.name),
                    };
                    if (!matched) return false;
                    agent.session.validateSessionId(row.id) catch return false;
                    return true;
                },
                .literal_title => |query| {
                    agent.session.validateSessionId(row.id) catch return false;
                    if (!agent.session.validLabel(row.name)) return false;
                    return (query.first(row.name) catch return false) != null;
                },
            }
        }
    };

    /// Select copied metadata from this already-owned snapshot. Never opens
    /// a session or returns a path/body. Match is exact and case-sensitive.
    /// Completion reports an omitted match or unexamined snapshot tail.
    pub fn selectHeaders(self: *const SessionList, allocator: Allocator, selector: SessionHeaderSelector, limit: usize) !SessionHeaderSelection {
        if (limit == 0 or limit > max_snapshot_header_results) return error.InvalidSessionHeaderLimit;
        switch (selector) {
            .exact_id => |id| try agent.session.validateSessionId(id),
            .exact_title => |title| if (!agent.session.validLabel(title)) return error.InvalidSessionHeaderQuery,
        }
        return self.selectMatchedHeaders(allocator, .{ .exact = selector }, limit);
    }

    /// Literal substring of an admitted title in this already-owned snapshot.
    /// Uses Unicode 17 lowercase without normalization, as in session search.
    /// Never searches IDs, paths or message text, and never opens a session.
    /// Returns independently owned ID/title copies in snapshot order.
    /// Same 1 to 64 result bound, 4096-row scan cap and completion as selectHeaders.
    pub fn searchHeadersByLiteralTitle(self: *const SessionList, allocator: Allocator, literal: []const u8, limit: usize) !SessionHeaderSelection {
        if (limit == 0 or limit > max_snapshot_header_results) return error.InvalidSessionHeaderLimit;
        if (!agent.session.validLabel(literal)) return error.InvalidSessionHeaderQuery;
        const query = session_literal.Query.init(literal) catch return error.InvalidSessionHeaderQuery;
        return self.selectMatchedHeaders(allocator, .{ .literal_title = &query }, limit);
    }

    fn selectMatchedHeaders(self: *const SessionList, allocator: Allocator, filter: HeaderMatch, limit: usize) !SessionHeaderSelection {
        var memory = std.heap.ArenaAllocator.init(allocator);
        errdefer memory.deinit();
        const a = memory.allocator();
        var matches: std.ArrayList(SelectedSessionHeader) = .empty;
        var inspected: usize = 0;
        var completion: SessionHeaderCompletion = if (self.entries.len > max_snapshot_header_scan)
            .scan_limit
        else
            .complete;

        for (self.entries[0..@min(self.entries.len, max_snapshot_header_scan)]) |*row| {
            inspected += 1;
            if (!filter.admits(row)) continue;
            if (matches.items.len == limit) {
                completion = .result_limit;
                break;
            }
            try matches.append(a, .{
                .id = try a.dupe(u8, row.id),
                .title = if (agent.session.validLabel(row.name)) try a.dupe(u8, row.name) else null,
            });
        }

        return .{
            .entries = try matches.toOwnedSlice(a),
            .inspected = inspected,
            .completion = completion,
            .memory = memory,
        };
    }

    pub fn deinit(self: *SessionList) void {
        agent.session.freeSessions(self.allocator, @constCast(self.entries));
        self.* = undefined;
    }
};

/// Detached candidate IDs only, ordered root to tip. This is a review,
/// not a grant, current-session handle or proof that a later fork will run.
pub const ActiveVisibleForkCandidates = struct {
    candidates: []const Candidate,
    memory: std.heap.ArenaAllocator,

    pub const Candidate = struct {
        entry_id: []const u8,
        target: Target,
    };

    pub const Target = union(enum) {
        empty_root,
        /// Index of the immediately preceding visible candidate that is
        /// also the physical parent of this candidate.
        candidate: usize,
        /// The parent is retained but not exposed in this view.
        retained,
    };

    pub const maximum_candidates: usize = 256;
    const max_source_bytes: usize = 64 * 1024;
    const max_presentation_scan: usize = 256 * 1024;

    pub fn deinit(self: *ActiveVisibleForkCandidates) void {
        self.memory.deinit();
        self.* = undefined;
    }

    fn snapshot(allocator: Allocator, session: *const agent.Session, checkpoint: ActiveHistoryCheckpoint) !ActiveVisibleForkCandidates {
        const physical_rows = session.entries.items.len;
        if (checkpoint.rows_before != physical_rows) return error.StaleActiveHistoryCheckpoint;
        var current = session.lastEntryId();
        if (current == null and checkpoint.ordinal != null) return error.StaleActiveHistoryCheckpoint;

        var positions: [maximum_candidates]usize = undefined;
        var count: usize = 0;
        var inspected: usize = 0;
        var charged_candidates: usize = 0;
        var before = physical_rows;
        var identifiers_left: usize = PreparedTreeInputs.max_identifier_bytes;
        var presentation_left: usize = max_presentation_scan;
        var source_left: usize = max_source_bytes;
        while (current) |id| {
            if (inspected == PreparedTreeInputs.max_rows or id.len > identifiers_left)
                return error.VisibleForkReviewLimit;
            const position = session.index.get(id) orelse return error.InvalidSession;
            if (position >= before) return error.InvalidSession;
            const entry = &session.entries.items[position];
            if (!std.mem.eql(u8, entry.id, id)) return error.InvalidSession;
            if (inspected == 0 and checkpoint.ordinal != @as(?usize, position))
                return error.StaleActiveHistoryCheckpoint;
            inspected += 1;
            identifiers_left -= id.len;
            before = position;
            current = entry.parent_id;

            // Match visible fork discovery, not the more permissive old
            // all-branch user-message list or the explicit fork operation.
            if (entry.kind != .message or !entry.canForkBefore() or entry.content.len == 0 or entry.is_error or
                entry.tool_call_id != null or entry.tool_calls_json != null or entry.tool_name != null) continue;
            if (entry.content.len > presentation_left) return error.VisibleForkReviewLimit;
            presentation_left -= entry.content.len;
            if (agent.transcript.hidden(entry) != null) continue;
            // Preserve the visible view's admitted-source budget even
            // though the result never owns or returns this message text.
            const source_bytes = entry.id.len +| entry.content.len;
            if (charged_candidates == positions.len or source_bytes > source_left) return error.VisibleForkReviewLimit;
            source_left -= source_bytes;
            charged_candidates += 1;
            // Charge the display before checking the optional authored view.
            if (entry.projected_assistant_rpc_text) |authored| {
                if (authored.len == 0) continue;
                if (authored.len > entry.content.len) return error.VisibleForkReviewLimit;
                var authored_entry = entry.*;
                authored_entry.content = authored;
                if (agent.transcript.hidden(&authored_entry) != null) continue;
            }
            positions[count] = position;
            count += 1;
        }

        var memory = std.heap.ArenaAllocator.init(allocator);
        errdefer memory.deinit();
        if (count == 0) return .{ .candidates = &.{}, .memory = memory };
        const a = memory.allocator();
        const result = try a.alloc(Candidate, count);
        const admitted = positions[0..count];
        std.mem.reverse(usize, admitted);
        for (admitted, result, 0..) |position, *candidate, i| {
            const entry = &session.entries.items[position];
            const target: Target = if (entry.parent_id) |parent|
                if (i != 0 and std.mem.eql(u8, parent, session.entries.items[admitted[i - 1]].id))
                    .{ .candidate = i - 1 }
                else
                    .retained
            else
                .empty_root;
            candidate.* = .{ .entry_id = try a.dupe(u8, entry.id), .target = target };
        }
        return .{ .candidates = result, .memory = memory };
    }
};

pub const ForkMessages = struct {
    messages: []const agent.Session.ForkMessage,
    memory: std.heap.ArenaAllocator,

    pub fn deinit(self: *ForkMessages) void {
        self.memory.deinit();
        self.* = undefined;
    }
};

fn guidedPrompt(a: Allocator, base: []const u8, level: []const u8) !?[]u8 {
    if (std.mem.eql(u8, level, "off")) return null;
    return try prompt_builder.assemble(a, .{ .base_prompt = base, .thinking_level = level });
}

pub fn createAgentSession(gpa: Allocator, io: Io, options: Options) !AgentSession {
    const level = try resources.thinkingLevel(options.thinking_level);
    if (options.max_turns == 0 or options.max_turns > 10000) return error.InvalidTurnLimit;
    if (options.cwd.len == 0) return error.InvalidWorkingDirectory;
    if (options.tool_home) |dir| {
        if (!std.fs.path.isAbsolute(dir) or std.mem.indexOfScalar(u8, dir, 0) != null) return error.InvalidHomeDirectory;
    }
    if (options.directory) |d| if (d.len == 0) return error.InvalidSessionDirectory;
    var owned = std.heap.ArenaAllocator.init(gpa);
    errdefer owned.deinit();
    const a = owned.allocator();
    if (!options.retry.valid()) return error.InvalidRetryPolicy;
    const native_extension = if (options.native_extension) |ex| try NativeExtensionLease.open(a, ex) else null;
    var model_memory = std.heap.ArenaAllocator.init(gpa);
    errdefer model_memory.deinit();
    const ma = model_memory.allocator();
    const prices = try pricing(ma, options.cost, options.image_output_rate);
    const cwd = try a.dupe(u8, options.cwd);
    const dir = try a.dupe(u8, options.directory orelse "");
    var store = try agent.session.Store.open(gpa, io, cwd, dir, .{
        .persist = options.directory != null,
        .session_id = options.id,
    });
    errdefer store.deinit();
    const granted = toolSet(options.tools);
    const names = try a.alloc([]const u8, granted.count());
    const base = try a.dupe(u8, options.system);
    const system = try guidedPrompt(gpa, base, level);
    errdefer if (system) |bytes| gpa.free(bytes);
    const config = agent.AgentConfig{
        .system_prompt = system orelse base,
        .context_prompt = try a.dupe(u8, options.context),
        .provider = try copied(ma, options.provider),
        .api = try copied(ma, options.api),
        .model = try copied(ma, options.model),
        .stream = options.stream,
        .block_images = !options.allow_images,
        .retry = options.retry,
        .price_book = prices,
        .max_turns = options.max_turns,
        .auto_compact = options.auto_compact,
        .compaction = options.compaction,
        .tool_filter = .{ .allow = toolNames(names, granted), .read_only = true },
        .tool_home = try copied(a, options.tool_home),
        .read_policy = options.read_policy,
    };
    const result: AgentSession = .{
        .gpa = gpa,
        .io = io,
        .memory = owned,
        .native_extension = native_extension,
        .model_memory = model_memory,
        .base_system = base,
        .base_compaction = options.compaction,
        .guided_system = system,
        .thinking_level = level,
        .granted_tools = granted,
        .retry_granted = options.retry.enabled and options.retry.max_retries != 0,
        .retry_limit_ceiling = if (options.retry.enabled) options.retry.max_retries else 0,
        .active_tools = granted,
        .tool_names = names,
        .cwd = cwd,
        .client = options.client,
        .store = store,
        .config = config,
        .queue = .{
            .gpa = gpa,
            .io = io,
            .steering = .{ .mode = options.steering_mode },
            .follow = .{ .mode = options.follow_up_mode },
        },
    };
    if (native_extension) |extension| extension.notify(.session_start);
    return result;
}

/// Copy and validate the initial cycling scope before opening the session
/// or notifying startup. The configured active client and model are unchanged.
/// Keep the supplied clients alive while registered or active.
pub fn createAgentSessionWithScopedModels(gpa: Allocator, io: Io, options: Options, models: []const Model) !AgentSession {
    if (models.len == 0) return createAgentSession(gpa, io, options);
    var scope = try Scope.init(gpa, models);
    errdefer scope.memory.deinit();
    var owner = try createAgentSession(gpa, io, options);
    // Startup receives no new owner handle. Publish the already-owned scope
    // before returning the owner; issuing its process-local stamp cannot fail.
    scope.stamp = scope_stamp_issuer.issue();
    owner.scope = scope;
    return owner;
}

/// One owner. Do not copy, move or deinitialize while running. This synchronous
/// facade does not spawn threads. From a listener, use only queue operations
/// (except clearQueue), state, unsubscribe, abort, isRetrying and abortRetry.
/// Only the explicit local deferred-custom listener may stage a custom row.
/// Do not mutate fields directly.
pub const AgentSession = struct {
    base_system: []const u8,
    base_compaction: agent.budget.Policy = .{},
    guided_system: ?[]u8,
    thinking_level: []const u8,
    gpa: Allocator,
    io: Io,
    memory: std.heap.ArenaAllocator,
    model_memory: std.heap.ArenaAllocator,
    declared_thinking_levels: ?[]const ThinkingLevel = null,
    declared_thinking_default: ?ThinkingLevel = null,
    scope: ?Scope = null,
    granted_tools: ToolSet,
    retry_granted: bool,
    retry_limit_ceiling: usize = 0,
    active_tools: ToolSet,
    tool_names: [][]const u8,
    cwd: []const u8,
    client: ai.ModelClient,
    config: agent.AgentConfig,
    store: agent.session.Store,
    pending_queue_listener: ?PendingQueueListener = null,
    queue: agent.inbox.Inbox,
    running: bool = false,
    reading_archive: bool = false,
    observers: std.ArrayList(ObserverSlot) = .empty,
    native_extension: ?NativeExtensionLease = null,
    history_selection_stamp: ?HistorySelectionStamp = null,
    deferred_custom_delivery: ?*DeferredCustomStage = null,

    pub fn deinit(self: *AgentSession) void {
        std.debug.assert(!self.running);
        if (self.pending_queue_listener != null) _ = self.unsubscribePendingQueue() catch unreachable;
        _ = self.detachNativeExtension() catch unreachable;
        self.observers.deinit(self.gpa);
        if (self.guided_system) |system| self.gpa.free(system);
        if (self.scope) |*scope| scope.memory.deinit();
        self.queue.deinit();
        self.store.deinit();
        self.model_memory.deinit();
        self.memory.deinit();
        self.* = undefined;
    }

    /// Copy inert registrations of this exact live owner; nil or detached
    /// leases have no rows. A detached copy does not prove a live lease.
    /// Capture from this owner again when formatting a current listing.
    pub fn getNativeExtensionCommands(self: *const AgentSession, allocator: Allocator) !NativeCommandSnapshot {
        if (self.running) return error.AgentBusy;
        const extension = self.native_extension orelse return .{};
        if (extension.commands.len == 0) return .{};

        var owned = std.heap.ArenaAllocator.init(allocator);
        errdefer owned.deinit();
        const a = owned.allocator();
        const id = try a.dupe(u8, extension.id);
        const synthetic_path = try std.mem.concat(a, u8, &.{ "<native:", id, ">" });
        const rows = try a.alloc(NativeCommandDescriptor, extension.commands.len);
        for (rows, extension.commands) |*out, row| out.* = try copyNativeCommandRow(a, row);
        return .{
            .rows = rows,
            .source_info = .{ .extension_id = id, .path = synthetic_path },
            .memory = owned,
        };
    }

    /// Detach only between prompts; emits shutdown exactly once if active.
    /// The owner stays busy while delivering shutdown, as during handoff.
    /// After success, the host can release the extension context.
    pub fn detachNativeExtension(self: *AgentSession) !bool {
        if (self.running) return error.AgentBusy;
        const extension = self.native_extension orelse return false;
        self.native_extension = null;
        self.running = true;
        defer self.finishDelivery();
        extension.notify(.shutdown);
        return true;
    }

    /// Transfer the borrowed context of the same installed lifecycle-only
    /// native lease. Keep the old context valid until this returns and the
    /// replacement valid until a later successful handoff or detach. No new
    /// manifest, callback or grant is admitted. Do not reenter the session
    /// from a lifecycle callback. Expected context is only a pointer check,
    /// not authentication or protection against address reuse.
    /// Returns false for the same context on this admitted lifecycle-only lease.
    pub fn handoffNativeExtensionContext(self: *AgentSession, expected: ?*anyopaque, replacement: ?*anyopaque) !bool {
        if (self.running) return error.AgentBusy;
        try self.queue.requireIdleModes();
        const old = self.native_extension orelse return error.NoNativeExtension;
        // Lease admission already pairs every non-lifecycle interest with
        // its exact callback. Do not transfer a shared context for any of them.
        if (old.observe_prompt != null or old.observe_activity != null or
            old.observe_session != null or old.observe_read_execution != null or
            old.before_session_transition != null)
            return error.NativeExtensionHandoffRequiresLifecycleOnly;
        if (old.context != expected) return error.StaleNativeExtensionContext;
        if (expected == replacement) return false;

        var next = old;
        next.context = replacement;
        // Fence SDK reentry for both lifecycle notifications. Do not begin a
        // turn: queueInput still requires the existing Inbox to be active.
        self.running = true;
        defer self.running = false;
        old.notify(.shutdown);
        self.native_extension = next;
        next.notify(.session_start);
        return true;
    }

    /// Register between prompts. Keep listener.context alive through
    /// unsubscribe or deinit. Subscriptions span changes of session/model.
    pub fn subscribe(self: *AgentSession, listener: Listener) !Subscription {
        if (self.running) return error.AgentBusy;
        if (self.observers.items.len >= 64 or subscription_issuer.exhausted()) return error.TooManyListeners;
        try self.observers.ensureUnusedCapacity(self.gpa, 1);
        const key = try subscription_issuer.issue();
        self.observers.appendAssumeCapacity(.{ .key = key, .listener = listener });
        return key;
    }

    pub fn unsubscribe(self: *AgentSession, token: Subscription) bool {
        if (self.reading_archive) return false;
        for (self.observers.items, 0..) |*item, i| {
            if (item.key != token or item.listener == null) continue;
            if (self.running) {
                item.listener = null;
            } else {
                _ = self.observers.orderedRemove(i);
            }
            return true;
        }
        return false;
    }

    /// Register one trusted callback on this owner between turns. No initial
    /// event: use getQueue for the current text. Reserve the existing Inbox
    /// byte bound now; on OOM the session stays unchanged and unregistered.
    /// Registration does not alter ordinary or per-call listener delivery.
    pub fn subscribePendingQueue(self: *AgentSession, listener: PendingQueueListener) !void {
        if (self.running) return error.AgentBusy;
        try self.queue.attachPendingTextObserver(deliverPendingQueueText);
        self.pending_queue_listener = listener;
    }

    /// Remove only this owner's registration, without delivering an event.
    /// Keep the borrowed context alive through removal or session deinit.
    pub fn unsubscribePendingQueue(self: *AgentSession) !bool {
        if (self.running) return error.AgentBusy;
        if (!try self.queue.detachPendingTextObserver()) return false;
        self.pending_queue_listener = null;
        return true;
    }

    fn deliverPendingQueueText(inbox: *agent.inbox.Inbox, text: agent.inbox.Snapshot) void {
        // The bridge is installed only on the queue field of this owner. No
        // pointer to the caller's movable idle AgentSession is kept at rest.
        const self: *AgentSession = @fieldParentPtr("queue", inbox);
        const listener = self.pending_queue_listener.?;
        const was_running = self.running;
        self.running = true;
        defer if (!was_running) self.finishDelivery();
        // A nested draft observer is not the opted-in FIFO listener. Hide
        // only the new batch slot, leaving the legacy singleton path intact.
        const fifo_slot: ?*DeferredCustomStage = if (self.deferred_custom_delivery) |slot|
            if (slot.fifo != null) slot else null
        else
            null;
        if (fifo_slot != null) self.deferred_custom_delivery = null;
        defer if (fifo_slot) |slot| {
            self.deferred_custom_delivery = slot;
        };
        listener.receive(listener.context, .{ .steering = text.steering, .follow_up = text.followUp });
    }

    fn finishDelivery(self: *AgentSession) void {
        var kept: usize = 0;
        for (self.observers.items) |item| {
            if (item.listener == null) continue;
            self.observers.items[kept] = item;
            kept += 1;
        }
        self.observers.shrinkRetainingCapacity(kept);
        self.running = false;
    }

    pub fn state(self: *AgentSession) State {
        const session = &self.store.session;
        return .{
            .session_id = session.id,
            .session_name = if (session.name.len == 0) null else session.name,
            .session_file = self.store.path,
            .active_leaf = session.lastEntryId(),
            .provider = self.config.provider,
            .model = self.config.model,
            .api = self.config.api,
            .thinking_level = self.thinking_level,
            .streaming_enabled = self.config.stream,
            .running = self.running,
            .compacting = self.queue.compacting.load(.acquire),
            .retrying = self.isRetrying(),
            .auto_retry = self.autoRetryEnabled(),
            .auto_compact = self.config.auto_compact,
            .pending_messages = self.pending(),
            .steering_mode = self.queueMode(.steer),
            .follow_up_mode = self.queueMode(.followUp),
            .active_tools = self.active_tools,
        };
    }

    /// The caller owns the returned RunResult; call result.deinit(gpa).
    /// Prompt text is literal. Slash commands and file references are not run.
    pub fn prompt(self: *AgentSession, text: []const u8, listener: ?Listener) !agent.RunResult {
        return self.promptInput(.{ .text = text }, listener);
    }

    fn prepare(self: *AgentSession, arena: Allocator, input: Input) ![]const ai.images.Image {
        if (input.images.len == 0 or input.text.len != 0) try validate(input.text);
        if (input.images.len > 0 and (self.config.block_images or self.config.model_blocks_images)) return error.ImagesBlocked;
        var builder: ai.images.Builder = .{};
        for (input.images) |bytes| try builder.add(arena, bytes);
        return builder.items.items;
    }

    fn notifyNativeActivity(self: *AgentSession, activity: NativePromptActivity) void {
        const extension = self.native_extension orelse return;
        if (extension.observe_activity) |callback| callback(extension.context, activity);
    }

    pub fn promptInput(self: *AgentSession, input: Input, listener: ?Listener) !agent.RunResult {
        return self.runPromptInput(input, if (listener) |local| CallListener{ .legacy = local } else null, null);
    }

    /// Stop only this local listener after its current event. The prompt and
    /// other listeners keep going. Never registered on the session.
    pub fn promptInputWithListenerControl(self: *AgentSession, input: Input, listener: PerCallListener) !agent.RunResult {
        return self.runPromptInput(input, CallListener{ .controlled = listener }, null);
    }

    /// Run the same single prompt with an explicit local completion. Submitted
    /// to the local engine does not mean a provider received the request.
    pub fn promptInputWithOutcome(self: *AgentSession, input: Input, listener: ?Listener) PromptCompletion {
        return self.runPromptCompletion(input, if (listener) |local| CallListener{ .legacy = local } else null);
    }

    /// Run one ordinary prompt with an explicitly chosen synchronous listener.
    /// The listener can stage at most one inert custom message. Only a
    /// completed, uncancelled run attempts an append, after tool results and
    /// the old run's Store/queue cleanup. No extra turn or callback is started.
    pub fn promptInputWithDeferredCustomMessage(self: *AgentSession, input: Input, listener: Listener) PromptWithDeferredCustom {
        var slot: DeferredCustomStage = .{ .gpa = self.gpa };
        defer slot.clear();
        const deferred_prompt_outcome = self.runPromptCompletion(input, .{ .deferred_custom = .{ .listener = listener, .stage = &slot } });
        return .{ .prompt = deferred_prompt_outcome, .custom = self.settleDeferredCustom(&slot, std.meta.activeTag(deferred_prompt_outcome)) };
    }

    /// Opt in to an inert deferred FIFO for this local listener only.
    /// At most eight messages and 64 KiB cumulative content are copied.
    /// Commit once after successful prompt settlement, then deliver each
    /// committed pair in FIFO order. The old prompt outcome stays separate.
    pub fn promptInputWithDeferredCustomMessages(self: *AgentSession, input: Input, listener: Listener, commits: CustomCommitListener) PromptWithDeferredCustom {
        var fifo: DeferredCustomFifo = .{};
        defer fifo.clear(self.gpa);
        var slot: DeferredCustomStage = .{ .gpa = self.gpa, .fifo = &fifo };
        defer slot.clear();
        const deferred_prompt_outcome = self.runPromptCompletion(input, .{ .deferred_custom = .{ .listener = listener, .stage = &slot } });
        return .{ .prompt = deferred_prompt_outcome, .custom = self.settleDeferredCustomFifo(&slot, &fifo, std.meta.activeTag(deferred_prompt_outcome), commits) };
    }

    fn runPromptCompletion(self: *AgentSession, input: Input, listener: ?CallListener) PromptCompletion {
        var entered_run = false;
        const result = self.runPromptInput(input, listener, &entered_run) catch |err| {
            if (!entered_run) return .{ .not_started = err };
            if (err == error.Aborted) return .aborted;
            return .{ .run_failed = err };
        };
        return if (result.hit_turn_limit) .{ .turn_limit = result } else .{ .completed = result };
    }

    /// Copies bytes immediately, and never mutates history on this stack.
    /// Only an explicitly opted-in local listener may call it. The legacy
    /// singleton still admits one message; the FIFO opt-in permits repeated
    /// admission. Any refusal closes the slot and frees tentative copies.
    /// Stage success is not a committed message.
    pub fn stageCustomMessageAfterRun(self: *AgentSession, message: CustomMessage) !DeferredCustomAdmission {
        const slot = self.deferred_custom_delivery orelse return error.DeferredCustomNotInLocalListener;
        if (slot.fifo) |fifo| return fifo.admit(slot, self, message);
        return slot.admit(self, message);
    }

    fn settleDeferredCustom(self: *AgentSession, slot: *const DeferredCustomStage, deferred_prompt_tag: std.meta.Tag(PromptCompletion)) DeferredCustomSettlement {
        if (slot.refused) |err| return .{ .stage_refused = err };
        const message = slot.message orelse return .not_staged;
        switch (deferred_prompt_tag) {
            .not_started => return .{ .discarded = .not_started },
            .aborted => return .{ .discarded = .aborted },
            .run_failed => return .{ .discarded = .run_failed },
            .turn_limit => return .{ .discarded = .turn_limit },
            .completed => {},
        }
        // Honor the old cancellation latch independently of the outcome.
        // The normal done path already closes Inbox admission.
        if (self.queue.aborted()) return .{ .discarded = .aborted };
        if (!slot.sameOwner(self)) return .{ .discarded = .owner_changed };
        if (self.queue.busy()) return .{ .append_refused = error.AgentBusy };
        self.sendCustomMessage(message) catch |err| return .{ .append_refused = err };
        return .committed;
    }

    fn settleDeferredCustomFifo(self: *AgentSession, slot: *const DeferredCustomStage, fifo: *const DeferredCustomFifo, deferred_prompt_tag: std.meta.Tag(PromptCompletion), commits: CustomCommitListener) DeferredCustomSettlement {
        if (slot.refused) |err| return .{ .stage_refused = err };
        if (fifo.count == 0) return .not_staged;
        switch (deferred_prompt_tag) {
            .not_started => return .{ .discarded = .not_started },
            .aborted => return .{ .discarded = .aborted },
            .run_failed => return .{ .discarded = .run_failed },
            .turn_limit => return .{ .discarded = .turn_limit },
            .completed => {},
        }
        if (self.queue.aborted()) return .{ .discarded = .aborted };
        if (!slot.sameOwner(self)) return .{ .discarded = .owner_changed };
        if (self.queue.busy()) return .{ .append_refused = error.AgentBusy };
        self.commitDeferredCustomFifo(fifo, commits) catch |err| return .{ .append_refused = err };
        return .committed;
    }

    fn commitDeferredCustomFifo(self: *AgentSession, fifo: *const DeferredCustomFifo, listener: CustomCommitListener) !void {
        try self.ensureSwitchable();
        try self.queue.requireIdleModes();
        const original = &self.store.session;
        var staged = try original.fork(self.gpa, original.id);
        errdefer staged.deinit();
        staged.saved_hash = original.saved_hash;
        staged.foreign_source = original.foreign_source;
        var ids: [8][]const u8 = undefined;
        for (fifo.rows[0..fifo.count], 0..) |message, index| {
            ids[index] = try staged.append(.{
                .id = "",
                .parent_id = staged.lastEntryId(),
                .role = "custom",
                .custom_type = message.custom_type,
                .display = message.display,
                .content = message.content,
                .timestamp_ms = @intCast(Io.Timestamp.now(self.io, .real).toMilliseconds()),
            });
        }
        try self.store.commitProjection(self.io, staged);

        // Repeat Part 1's non-run read-only fence for the whole committed
        // FIFO. The stable row IDs and contents are already held; no
        // allocation or other fallible operation remains after the save.
        self.running = true;
        self.reading_archive = true;
        defer {
            self.reading_archive = false;
            self.running = false;
        }
        for (ids[0..fifo.count]) |id| {
            const committed = self.store.session.entry(id).?;
            var event: CustomCommitEvent = .{
                .kind = .message_start,
                .entry_id = committed.id,
                .message = .{
                    .custom_type = committed.custom_type.?,
                    .content = committed.content,
                    .display = committed.display,
                },
            };
            listener.receive(listener.context, event);
            event.kind = .message_end;
            listener.receive(listener.context, event);
        }
    }

    fn runPromptInput(self: *AgentSession, caller_input: Input, listener: ?CallListener, entered_run: ?*bool) !agent.RunResult {
        if (self.running) return error.AgentBusy;
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const images = try self.prepare(arena, caller_input);
        // The submitted text must not change during pre-input notifications.
        var input = caller_input;
        input.text = try arena.dupe(u8, caller_input.text);
        self.running = true;
        defer self.finishDelivery();
        var outcome: ?NativePromptOutcome = null;
        defer if (outcome) |prompt_outcome| {
            if (self.native_extension) |extension| {
                if (extension.observe_prompt) |callback| callback(extension.context, prompt_outcome);
            }
        };
        self.queue.begin(try self.store.session.branchEntryCountAt(null));
        defer self.queue.finish();
        var config = self.config;
        config.inbox = &self.queue;
        config.input_images = images;
        if (self.native_extension) |extension| {
            if (extension.observe_read_execution) |callback| {
                config.read_execution = .{ .context = extension.context, .receive = callback };
            }
        }
        var delivery = Delivery{ .session = self, .local = listener };
        const activity = if (self.native_extension) |extension| extension.observe_activity != null else false;
        const observing = listener != null or self.observers.items.len != 0 or activity;
        if (activity) self.notifyNativeActivity(.prompt_started);
        if (entered_run) |entered| entered.* = true;
        const result = agent.runStored(self.gpa, self.io, self.cwd, self.client, &self.store, input.text, config, if (observing) Delivery.dispatch else null, if (observing) &delivery else null) catch |err| {
            outcome = if (err == error.Aborted) .aborted else .failed;
            return err;
        };
        if (delivery.completed_receipt)
            delivery.deliver(.{ .kind = .done, .text = result.final_text });
        outcome = .succeeded;
        return result;
    }

    pub fn steer(self: *AgentSession, text: []const u8) !void {
        try self.queueInput(.steer, .{ .text = text });
    }

    pub fn followUp(self: *AgentSession, text: []const u8) !void {
        try self.queueInput(.followUp, .{ .text = text });
    }

    pub fn queueInput(self: *AgentSession, kind: QueueKind, input: Input) !void {
        if (self.reading_archive) return error.TurnAlreadyFinished;
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        const images = try self.prepare(scratch.allocator(), input);
        try self.queue.pushInput(kind, input.text, images, true);
    }

    pub fn setQueueMode(self: *AgentSession, kind: QueueKind, mode: QueueMode) void {
        if (self.reading_archive) return;
        self.queue.setMode(kind, mode);
    }

    pub fn queueMode(self: *AgentSession, kind: QueueKind) QueueMode {
        return self.queue.modeFor(kind);
    }

    fn copyQueue(self: *AgentSession, allocator: Allocator, clear_after_copy: bool) !QueueSnapshot {
        var memory = std.heap.ArenaAllocator.init(allocator);
        errdefer memory.deinit();
        const snapshot = try self.queue.snapshot(memory.allocator(), clear_after_copy);
        return .{ .memory = memory, .steering = snapshot.steering, .follow_up = snapshot.followUp };
    }

    /// Owned text-only copy. Call deinit when finished.
    pub fn getQueue(self: *AgentSession, allocator: Allocator) !QueueSnapshot {
        return self.copyQueue(allocator, false);
    }

    /// View both lanes without copying any queued content; safe from a listener.
    /// A revision is only for polling this live session. Null means unchanged;
    /// pass null as the argument for a fresh inventory regardless of revision.
    pub fn inspectPendingQueue(self: *AgentSession, after_revision: ?u64) ?QueueInventory {
        return self.queue.inspect(after_revision);
    }

    /// Fresh, kind-only preview of one pending lane in that lane's FIFO
    /// order. Safe from a listener. Supply a positive limit up to
    /// QueueLanePreview.maximum_items. This does not reserve work or say
    /// whether an item may be taken at the moment.
    pub fn previewPendingLane(self: *AgentSession, kind: QueueKind, limit: usize) error{InvalidQueuePreviewLimit}!QueueLanePreview {
        return self.queue.previewPendingLane(kind, limit);
    }

    /// Atomically take pending steering and follow-up texts in admission order.
    /// Useful for restoring drafts in a UI. A failed allocation leaves both
    /// queues unchanged. This does not interrupt the active turn, and can be
    /// called from a listener. Attachments are never returned. Call deinit.
    pub fn takePendingQueue(self: *AgentSession, allocator: Allocator) !QueueSnapshot {
        // Reader admission holds the Inbox idle and empty. Do not turn an
        // empty take into a queue notification on the reader's stack.
        if (self.reading_archive) return .{
            .memory = std.heap.ArenaAllocator.init(allocator),
            .steering = &.{},
            .follow_up = &.{},
        };
        return self.copyQueue(allocator, true);
    }

    /// Take only unaccompanied text from one lane, leaving image-bearing drafts
    /// and the other lane intact. Safe from a listener. Call deinit when finished.
    pub fn takePendingTextDrafts(self: *AgentSession, allocator: Allocator, kind: QueueKind) !QueueSnapshot {
        var memory = std.heap.ArenaAllocator.init(allocator);
        errdefer memory.deinit();
        const texts = try self.queue.takeTextDrafts(memory.allocator(), kind);
        return .{
            .memory = memory,
            .steering = if (kind == .steer) texts else &.{},
            .follow_up = if (kind == .followUp) texts else &.{},
        };
    }

    /// Atomically take both lanes' pending plaintext drafts, preserving
    /// each lane's order, attachments and already claimed work. Allocation
    /// failure leaves both lanes unchanged. Safe from a prompt listener.
    /// Call deinit on the returned snapshot.
    pub fn takePendingPlainTextDrafts(self: *AgentSession, allocator: Allocator) !QueueSnapshot {
        var memory = std.heap.ArenaAllocator.init(allocator);
        errdefer memory.deinit();
        const pending_text = try self.queue.takeAllPlainDrafts(memory.allocator());
        return .{ .memory = memory, .steering = pending_text.steering, .follow_up = pending_text.followUp };
    }

    /// Discard only queued drafts in this lane, never an already claimed
    /// batch or the active turn. Safe from a listener; no payload is returned.
    pub fn discardPendingLane(self: *AgentSession, kind: QueueKind) usize {
        return self.queue.discardPendingLane(kind);
    }

    /// Move only pending drafts to the other lane's tail between turns. No
    /// text or attachments are copied out or returned.
    pub fn movePendingLane(self: *AgentSession, from: QueueKind, to: QueueKind) !usize {
        if (self.running) return error.AgentBusy;
        return self.queue.movePendingLane(from, to);
    }

    /// Take only the selected lane's first draft while idle. Null means empty;
    /// an attachment-bearing head is never skipped. Free text with allocator.
    pub fn takeFrontPendingTextDraft(self: *AgentSession, allocator: Allocator, kind: QueueKind) !?[]u8 {
        if (self.running) return error.AgentBusy;
        return self.queue.takeFrontTextDraft(allocator, kind);
    }

    /// Use the preview revision for this lane of this same live session.
    /// Pending changes in either lane can make it stale; a saturated
    /// revision is unusable. This is not an owner or lifetime token.
    /// A fresh empty lane returns null. Free any returned text with allocator.
    pub fn takeFrontPendingTextDraftAtRevision(self: *AgentSession, allocator: Allocator, kind: QueueKind, reviewed_revision: u64) !?[]u8 {
        if (self.running) return error.AgentBusy;
        return self.queue.takeFrontTextDraftAtRevision(allocator, kind, reviewed_revision);
    }

    pub fn abort(self: *AgentSession) bool {
        return self.queue.abort();
    }

    /// Valid from a listener. Cancel only a pending backoff; do not
    /// cancel an unrelated call, clear queued messages or disable retries.
    pub fn abortRetry(self: *AgentSession) bool {
        return self.queue.abortRetry();
    }

    pub fn isRetrying(self: *const AgentSession) bool {
        return self.queue.retrying.load(.acquire);
    }

    pub fn autoRetryEnabled(self: *const AgentSession) bool {
        return self.config.retry.enabled and self.config.retry.max_retries != 0;
    }

    /// Change only the retry count granted at construction. Zero suspends
    /// retries without changing the enabled toggle. Backoff and the separate
    /// total model-turn limit are unchanged.
    pub fn setAutoRetryLimit(self: *AgentSession, max_retries: usize) !void {
        try self.ensureSwitchable();
        if (!self.retry_granted) return error.RetryNotGranted;
        if (max_retries > self.retry_limit_ceiling) return error.RetryLimitExceedsGrant;
        self.config.retry.max_retries = max_retries;
    }

    /// Restore or narrow only the retry budget the owner opted into.
    /// The limit, backoff and total model-turn budget stay unchanged.
    pub fn setAutoRetryEnabled(self: *AgentSession, enabled: bool) !void {
        try self.ensureSwitchable();
        if (enabled and !self.retry_granted) return error.RetryNotGranted;
        self.config.retry.enabled = enabled;
    }

    pub fn pending(self: *AgentSession) usize {
        return self.queue.count();
    }

    pub fn clearQueue(self: *AgentSession) !void {
        if (self.running) return error.AgentBusy;
        self.queue.clear();
    }

    pub fn contextUsage(self: *AgentSession) !agent.budget.Usage {
        if (self.running) return error.AgentBusy;
        return self.config.contextUsage(self.gpa, &self.store.session);
    }

    /// Preview the existing first-prompt local compaction decision for a
    /// host-supplied token estimate. No text, IDs, requests or writes; the
    /// forecast does not reserve capacity or predict post-tool compaction.
    pub fn forecastAutomaticCompaction(self: *const AgentSession, pending_tokens_estimate: usize) !FirstPromptCompactionForecast {
        if (self.running) return error.AgentBusy;
        return self.config.forecastFirstCompaction(self.gpa, &self.store.session, pending_tokens_estimate);
    }

    /// This copy reports recorded evidence only; get a separate typed
    /// contextUsage if a local planning projection is useful.
    pub fn usageEvidence(self: *const AgentSession) !SessionUsageEvidence {
        if (self.running) return error.AgentBusy;
        return self.store.session.usageEvidence();
    }

    /// Owned numeric evidence from the selected stored ancestry only.
    /// This is neither a context estimate nor an account of all stored work.
    pub fn activeUsageEvidence(self: *const AgentSession) !SessionUsageEvidence {
        if (self.running) return error.AgentBusy;
        return self.store.session.activeUsageEvidence();
    }

    /// Read recorded usage from an exact branch of this session without
    /// selecting it. Empty root is explicit and contains no observations.
    pub fn branchUsageEvidence(self: *const AgentSession, anchor: UsageBranchAnchor) !SessionUsageEvidence {
        if (self.running) return error.AgentBusy;
        return self.store.session.branchUsageEvidence(anchor);
    }

    /// Original receipts on the selected live ancestry. In-memory lineage
    /// may outlive compaction, but is never reconstructed from replay rows.
    pub fn originalActiveUsageEvidence(self: *const AgentSession) !OriginalUsageEvidence {
        if (self.running) return error.AgentBusy;
        return self.store.session.originalActiveUsageEvidence();
    }

    /// Split retained original active receipts by one explicitly selected
    /// kind. Both components preserve missing values and observed zeros.
    /// This is not a context estimate, price, invoice or provider claim.
    pub fn reconcileOriginalActiveUsage(self: *const AgentSession, kind: OriginalUsageReceiptKind) !OriginalUsageReconciliation {
        if (self.running) return error.AgentBusy;
        return self.store.session.reconcileOriginalActiveUsage(kind);
    }

    /// Read one exact held anchor without selecting it, or an explicit
    /// empty root. This is not a context-size or billing observation.
    pub fn originalBranchUsageEvidence(self: *const AgentSession, anchor: UsageBranchAnchor) !OriginalUsageEvidence {
        if (self.running) return error.AgentBusy;
        return self.store.session.originalBranchUsageEvidence(anchor);
    }

    /// Split original receipts at an exact stored entry or explicit empty
    /// root without selecting it. This is not a context estimate or a bill.
    pub fn reconcileOriginalBranchUsage(self: *const AgentSession, anchor: UsageBranchAnchor, kind: OriginalUsageReceiptKind) !OriginalUsageReconciliation {
        if (self.running) return error.AgentBusy;
        return self.store.session.reconcileOriginalBranchUsage(anchor, kind);
    }

    /// Stats strings borrow the session through its next mutation.
    pub fn stats(self: *AgentSession) !agent.Session.Stats {
        if (self.running) return error.AgentBusy;
        return self.config.sessionStats(self.gpa, &self.store.session, self.store.path);
    }

    /// Owned snapshot of recorded model identities and usage. Call deinit.
    pub fn modelStats(self: *AgentSession, allocator: Allocator) !ModelStats {
        if (self.running) return error.AgentBusy;
        return self.store.session.modelStats(allocator);
    }

    /// Owned opt-in model groups for one exact branch, without selecting it.
    pub fn branchModelStats(self: *const AgentSession, allocator: Allocator, anchor: UsageBranchAnchor) !ModelStats {
        if (self.running) return error.AgentBusy;
        return self.store.session.branchModelStats(allocator, anchor);
    }

    pub fn label(self: *AgentSession, entry_id: []const u8, name: ?[]const u8) !void {
        if (self.running) return error.AgentBusy;
        try self.store.bookmark(self.io, entry_id, name);
    }

    /// Caller owns the result. Active text only; no raw tool payloads.
    pub fn transcript(self: *AgentSession, allocator: Allocator) !Transcript {
        if (self.running) return error.AgentBusy;
        return Transcript.init(allocator, &self.store.session);
    }

    /// The live graph may be a projected subset of an imported archive.
    /// Copy only IDs and links, including hidden siblings, not message bodies.
    /// Returned indices borrow from this snapshot until SessionTree.deinit.
    pub fn getTree(self: *AgentSession, allocator: Allocator) !SessionTree {
        if (self.running) return error.AgentBusy;
        const current = &self.store.session;
        return SessionTree.snapshot(allocator, current.entries.items, current.lastEntryId());
    }

    /// Owned newest-first links from this session only. Use a returned next ID
    /// as another explicit entry anchor while reading the same live session.
    pub fn getBranchLinks(self: *const AgentSession, allocator: Allocator, anchor: BranchLinkPage.Anchor, limits: BranchLinkPage.Limits) !BranchLinkPage {
        if (self.running) return error.AgentBusy;
        return BranchLinkPage.snapshot(allocator, &self.store.session, anchor, limits);
    }

    /// Count the same active ancestry as getMessages without allocating a
    /// snapshot or copying content. Includes active summary/replay entries.
    pub fn getMessageCount(self: *AgentSession) !usize {
        if (self.running) return error.AgentBusy;
        return self.store.session.branchEntryCountAt(null);
    }

    /// Includes inactive branches and compaction projections, not the header.
    pub fn getEntryCount(self: *AgentSession) !usize {
        if (self.running) return error.AgentBusy;
        return self.store.session.entries.items.len;
    }

    /// Copy one entry without duplicating the rest of the tree. If present
    /// the caller owns the result. Call EntrySnapshot.deinit.
    pub fn getEntry(self: *AgentSession, allocator: Allocator, id: []const u8) !?EntrySnapshot {
        if (self.running) return error.AgentBusy;
        const entry = self.store.session.entry(id) orelse return null;
        return try EntrySnapshot.init(allocator, entry);
    }

    pub fn getLeafEntry(self: *AgentSession, allocator: Allocator) !?EntrySnapshot {
        if (self.running) return error.AgentBusy;
        const leaf = self.store.session.lastEntryId() orelse return null;
        return self.getEntry(allocator, leaf);
    }

    /// Copy the label alone; free the result with the supplied allocator.
    pub fn getLabel(self: *AgentSession, allocator: Allocator, id: []const u8) !?[]u8 {
        if (self.running) return error.AgentBusy;
        const entry = self.store.session.entry(id) orelse return null;
        const name = entry.label orelse return null;
        return try allocator.dupe(u8, name);
    }

    /// Caller owns the result. Includes inactive branches and projections.
    pub fn getEntries(self: *AgentSession, allocator: Allocator) !History {
        return self.getEntriesSince(allocator, null);
    }

    /// Exclusive cursor in file order, like typed RPC get_entries.since.
    /// Refresh after a session change; IDs need not be globally unique.
    pub fn getEntriesSince(self: *AgentSession, allocator: Allocator, since: ?[]const u8) !History {
        if (self.running) return error.AgentBusy;
        return History.snapshot(allocator, &self.store.session, .{ .after = since });
    }

    fn activeHistoryTipOrdinal(session: *const agent.Session) !?usize {
        const id = session.lastEntryId() orelse return null;
        const at = session.index.get(id) orelse return error.InvalidSession;
        if (at >= session.entries.items.len or !std.mem.eql(u8, session.entries.items[at].id, id)) return error.InvalidSession;
        return at;
    }

    /// Capture the selected boundary, including an explicitly empty root.
    /// This does not allocate, copy transcript data or change selection.
    pub fn checkpointActiveHistory(self: *AgentSession) !ActiveHistoryCheckpoint {
        if (self.running) return error.AgentBusy;
        const session = &self.store.session;
        const ordinal = try activeHistoryTipOrdinal(session);
        const stamp = self.history_selection_stamp orelse
            issueHistorySelectionStamp() orelse return error.HistoryCheckpointsExhausted;
        self.history_selection_stamp = stamp;
        return .{ .stamp = stamp, .ordinal = ordinal, .rows_before = session.entries.items.len };
    }

    pub const max_active_history_checkpoint_rows = 4096;

    fn activeHistorySuffixCount(session: *const agent.Session, checkpoint: ActiveHistoryCheckpoint) !usize {
        if (checkpoint.rows_before > session.entries.items.len) return error.StaleActiveHistoryCheckpoint;
        if (checkpoint.ordinal) |ordinal| {
            if (ordinal >= checkpoint.rows_before) return error.StaleActiveHistoryCheckpoint;
        }
        var count: usize = 0;
        var before = session.entries.items.len;
        var tip = session.lastEntryId();
        while (tip) |id| {
            const at = session.index.get(id) orelse return error.InvalidSession;
            if (at >= before) return error.InvalidSession;
            const row = &session.entries.items[at];
            if (!std.mem.eql(u8, row.id, id)) return error.InvalidSession;
            if (checkpoint.ordinal) |anchor| {
                if (at == anchor) return count;
            } else if (row.kind != .message) return error.StaleActiveHistoryCheckpoint;
            // A new suffix cannot include a row that predated capture.
            // With an empty checkpoint this also rejects projected roots.
            if (at < checkpoint.rows_before) return error.StaleActiveHistoryCheckpoint;
            if (count >= max_active_history_checkpoint_rows) return error.ActiveHistoryCheckpointTooManyRows;
            count += 1;
            before = at;
            tip = row.parent_id;
        }
        if (checkpoint.ordinal != null) return error.StaleActiveHistoryCheckpoint;
        return count;
    }

    /// Exclusive selected-branch suffix in ancestry order. Stale/foreign
    /// stamps and missing ancestry are refused before copying any entry.
    /// The legacy file-order cursor is deliberately separate.
    pub fn getActiveEntriesSinceCheckpoint(self: *const AgentSession, allocator: Allocator, checkpoint: ActiveHistoryCheckpoint) !History {
        if (self.running) return error.AgentBusy;
        const stamp = self.history_selection_stamp orelse return error.StaleActiveHistoryCheckpoint;
        if (stamp != checkpoint.stamp) return error.StaleActiveHistoryCheckpoint;
        const session = &self.store.session;
        const count = try activeHistorySuffixCount(session, checkpoint);
        return History.snapshot(allocator, session, .{ .active_suffix = count });
    }

    /// Read an oldest-first page from an existing active history checkpoint.
    /// This may scan the same entire bounded unread suffix as the legacy
    /// checkpoint read, but copies only admitted page rows. A complete page
    /// is not a frozen snapshot: its continuation can poll later appends.
    pub fn getActiveHistoryPage(self: *const AgentSession, allocator: Allocator, origin: ActiveHistoryCheckpoint, limits: ActiveHistoryPage.Limits) !ActiveHistoryPage {
        if (self.running) return error.AgentBusy;
        const stamp = self.history_selection_stamp orelse return error.StaleActiveHistoryCheckpoint;
        if (stamp != origin.stamp) return error.StaleActiveHistoryCheckpoint;
        if (limits.max_rows == 0 or limits.max_rows > ActiveHistoryPage.maximum_rows or
            limits.max_copy_bytes == 0 or limits.max_copy_bytes > ActiveHistoryPage.maximum_copy_bytes)
            return error.InvalidActiveHistoryPageLimits;
        const session = &self.store.session;
        const unread = try activeHistorySuffixCount(session, origin);
        return ActiveHistoryPage.snapshot(allocator, session, origin, unread, limits);
    }

    fn selectedHistorySuffixCount(session: *const agent.Session, selected: []const u8, captured_rows: usize, after: ?usize) !usize {
        var current: ?[]const u8 = selected;
        var before = captured_rows;
        var count: usize = 0;
        while (current) |id| {
            const at = session.index.get(id) orelse return error.InvalidSession;
            if (at >= before) return error.InvalidSession;
            const row = &session.entries.items[at];
            if (!std.mem.eql(u8, row.id, id)) return error.InvalidSession;
            if (after) |ordinal| if (at == ordinal) return count;
            if (count >= max_active_history_checkpoint_rows) return error.ActiveHistoryCheckpointTooManyRows;
            count += 1;
            before = at;
            current = row.parent_id;
        }
        if (after != null) return error.StaleActiveHistoryCheckpoint;
        return count;
    }

    /// Read oldest-first through the same exact held entry as getBranch.
    /// Start with a fresh checkpoint of this owner; resume with the same
    /// entry ID. Appends cannot extend the selected tip. The live selection
    /// is not changed, and reselecting or replacing it invalidates the cursor.
    pub fn getSelectedHistoryPage(self: *const AgentSession, allocator: Allocator, selected_tip: []const u8, position: SelectedHistoryPage.Position, limits: ActiveHistoryPage.Limits) !SelectedHistoryPage {
        if (self.running) return error.AgentBusy;
        const stamp = self.history_selection_stamp orelse return error.StaleActiveHistoryCheckpoint;
        const request_stamp = switch (position) {
            .start => |origin| origin.stamp,
            .continuation => |cursor| cursor.stamp,
        };
        if (stamp != request_stamp) return error.StaleActiveHistoryCheckpoint;
        if (limits.max_rows == 0 or limits.max_rows > ActiveHistoryPage.maximum_rows or
            limits.max_copy_bytes == 0 or limits.max_copy_bytes > ActiveHistoryPage.maximum_copy_bytes)
            return error.InvalidActiveHistoryPageLimits;

        const session = &self.store.session;
        const bounds: struct { rows: usize, tip: ?usize, after: ?usize } = switch (position) {
            .start => |origin| start: {
                if (origin.rows_before != session.entries.items.len) return error.StaleActiveHistoryCheckpoint;
                if (origin.ordinal != (try activeHistoryTipOrdinal(session))) return error.StaleActiveHistoryCheckpoint;
                break :start .{ .rows = origin.rows_before, .tip = null, .after = null };
            },
            .continuation => |cursor| resumed: {
                if (cursor.captured_rows > session.entries.items.len or cursor.selected_tip >= cursor.captured_rows or
                    cursor.ordinal > cursor.selected_tip) return error.StaleActiveHistoryCheckpoint;
                break :resumed .{ .rows = cursor.captured_rows, .tip = cursor.selected_tip, .after = cursor.ordinal };
            },
        };
        const tip_ordinal = session.index.get(selected_tip) orelse return error.UnknownEntry;
        if (tip_ordinal >= session.entries.items.len) return error.InvalidSession;
        const id = session.entries.items[tip_ordinal].id;
        if (!std.mem.eql(u8, id, selected_tip)) return error.InvalidSession;
        if (tip_ordinal >= bounds.rows) return error.StaleActiveHistoryCheckpoint;
        if (bounds.tip) |previous_tip| if (tip_ordinal != previous_tip) return error.StaleActiveHistoryCheckpoint;

        const unread = try selectedHistorySuffixCount(session, id, bounds.rows, bounds.after);
        var page = try ActiveHistoryPage.snapshotAt(allocator, session, .{ .entry = id }, .{
            .stamp = stamp,
            .ordinal = bounds.after,
            .rows_before = bounds.rows,
        }, unread, limits);
        errdefer page.deinit();
        const ordinal = page.continuation.ordinal orelse return error.InvalidSession;
        return .{
            .entries = page.entries,
            .continuation = .{
                .stamp = stamp,
                .captured_rows = bounds.rows,
                .selected_tip = tip_ordinal,
                .ordinal = ordinal,
            },
            .completion = page.completion,
            .memory = page.memory,
        };
    }

    /// Caller owns the result. Only active ancestry, in context order. Does
    /// not include system prompts or transport-only replay repairs.
    pub fn getMessages(self: *AgentSession, allocator: Allocator) !History {
        return self.getBranch(allocator, null);
    }

    /// Root through an arbitrary entry, inclusive. Null selects the live
    /// leaf. History.leaf remains the live leaf, not the requested entry.
    pub fn getBranch(self: *AgentSession, allocator: Allocator, from: ?[]const u8) !History {
        if (self.running) return error.AgentBusy;
        return History.snapshot(allocator, &self.store.session, .{ .branch = from });
    }

    /// Direct children in file order. Null selects root entries.
    pub fn getChildren(self: *AgentSession, allocator: Allocator, parent: ?[]const u8) !History {
        if (self.running) return error.AgentBusy;
        return History.snapshot(allocator, &self.store.session, .{ .children = parent });
    }

    /// Copy the last active assistant text, or null for an empty normal
    /// stop. Free with the supplied allocator.
    pub fn getLastAssistantText(self: *AgentSession, allocator: Allocator) !?[]u8 {
        if (self.running) return error.AgentBusy;
        const value = self.store.session.lastAssistantText() orelse return null;
        return try allocator.dupe(u8, value);
    }

    /// Copy only a completed visible answer to the current stored user
    /// turn. An imported image placeholder is not authored answer text.
    /// A blocked, unfinished or tool-only turn does not fall back to older
    /// text. Free any returned bytes with the supplied allocator.
    pub fn getCurrentTurnAssistantText(self: *const AgentSession, allocator: Allocator) !?[]u8 {
        if (self.running) return error.AgentBusy;
        return switch (try agent.transcript.currentTurnAssistantRpcText(&self.store.session)) {
            .complete => |text| try allocator.dupe(u8, text),
            else => null,
        };
    }

    /// All branches including inactive private user turns. No hidden
    /// system prompts or provider continuations. Call ForkMessages.deinit.
    pub fn getUserMessagesForForking(self: *AgentSession, allocator: Allocator) !ForkMessages {
        if (self.running) return error.AgentBusy;
        var memory = std.heap.ArenaAllocator.init(allocator);
        errdefer memory.deinit();
        const a = memory.allocator();
        const messages = try self.store.session.forkMessages(a);
        for (messages) |*msg| {
            msg.entryId = try a.dupe(u8, msg.entryId);
            msg.text = try a.dupe(u8, msg.text);
        }
        return .{ .messages = messages, .memory = memory };
    }

    /// Review only visible fork candidates on the exact current ancestry.
    /// Use checkpointActiveHistory, not a stale selection or a partial
    /// page continuation. Only the caller owns the returned metadata.
    /// This does not select, open, write or copy any branch or draft.
    pub fn reviewActiveVisibleForkCandidates(self: *AgentSession, allocator: Allocator, checkpoint: ActiveHistoryCheckpoint) !ActiveVisibleForkCandidates {
        try self.ensureSwitchable();
        const stamp = self.history_selection_stamp orelse return error.StaleActiveHistoryCheckpoint;
        if (stamp != checkpoint.stamp) return error.StaleActiveHistoryCheckpoint;
        return ActiveVisibleForkCandidates.snapshot(allocator, &self.store.session, checkpoint);
    }

    /// Idle, non-triggering subset of Pi sendCustomMessage. Append literal
    /// context to the selected branch without sending a prompt or running a
    /// command. The previous tree remains live until persistence succeeds.
    pub fn sendCustomMessage(self: *AgentSession, message: CustomMessage) !void {
        try self.ensureSwitchable();
        _ = try self.commitCustomMessage(message);
    }

    /// Deliver a pair only after this call's custom record has committed.
    /// The listener is not registered or retained, and cannot start a prompt
    /// or mutate this owner during either notification.
    pub fn sendCustomMessageWithCommitListener(self: *AgentSession, message: CustomMessage, listener: CustomCommitListener) !void {
        try self.ensureSwitchable();
        try self.queue.requireIdleModes();
        const id = try self.commitCustomMessage(message);
        const committed = self.store.session.entry(id).?;

        // Use the existing non-run read-only callback fence. The Inbox is
        // idle and empty and neither notification begins a turn.
        self.running = true;
        self.reading_archive = true;
        defer {
            self.reading_archive = false;
            self.running = false;
        }
        var event: CustomCommitEvent = .{
            .kind = .message_start,
            .entry_id = committed.id,
            .message = .{
                .custom_type = committed.custom_type.?,
                .content = committed.content,
                .display = committed.display,
            },
        };
        listener.receive(listener.context, event);
        event.kind = .message_end;
        listener.receive(listener.context, event);
    }

    fn commitCustomMessage(self: *AgentSession, message: CustomMessage) ![]const u8 {
        try message.validateForStorage();

        const original = &self.store.session;
        var staged = try original.fork(self.gpa, original.id);
        errdefer staged.deinit();
        staged.saved_hash = original.saved_hash;
        staged.foreign_source = original.foreign_source;
        const id = try staged.append(.{
            .id = "",
            .parent_id = staged.lastEntryId(),
            .role = "custom",
            .custom_type = message.custom_type,
            .display = message.display,
            .content = message.content,
            .timestamp_ms = @intCast(Io.Timestamp.now(self.io, .real).toMilliseconds()),
        });
        try self.store.commitProjection(self.io, staged);
        // append returns the stable row ID, not the separately owned tip.
        // commitProjection adopts this row's allocation without copying it.
        return id;
    }

    const NativePreflight = union(enum) {
        fork_before: ?[]const u8,
        fork_branch,
        tree,
    };

    fn checkNativeSessionPreflight(self: *AgentSession, preflight: NativePreflight) !void {
        const extension = self.native_extension orelse return;
        const callback = extension.before_session_transition orelse return;
        if (self.running or self.queue.busy()) return error.AgentBusy;
        const operation: NativeSessionOperation = switch (preflight) {
            .fork_before => |parent| blk: {
                // The legacy Store checks this immediate anchor on entry.
                // Do not report an invalid candidate to the preflight.
                if (parent) |id| if (!self.store.session.index.contains(id)) return error.UnknownEntry;
                break :blk .fork;
            },
            .fork_branch => .fork,
            .tree => .tree,
        };
        // Use the same callback fence and cleanup as the native observer.
        // The queue stays inactive, so this cannot admit a new prompt draft.
        self.running = true;
        defer self.finishDelivery();
        if (callback(extension.context, operation) == .refuse) return error.NativeSessionTransitionRefused;
    }

    fn observeCommitted(self: *AgentSession, change: NativeSessionChange) void {
        switch (change) {
            .created, .cloned, .forked, .switched, .imported, .compacted, .tree_moved => self.history_selection_stamp = null,
            else => {},
        }
        const extension = self.native_extension orelse return;
        const callback = extension.observe_session orelse return;
        // Trusted observers may observe, not nest session-mutating operations.
        // The pending queue and raw event behavior are unchanged.
        std.debug.assert(!self.running);
        self.running = true;
        defer self.finishDelivery();
        callback(extension.context, change);
    }

    pub fn setSessionName(self: *AgentSession, raw: []const u8) !void {
        if (self.running) return error.AgentBusy;
        const name = try agent.session.displayName(raw, true);
        const changed = !std.mem.eql(u8, self.store.session.name, name);
        try self.store.rename(self.io, name);
        if (changed) self.observeCommitted(.renamed);
    }

    fn ensureSwitchable(self: *AgentSession) !void {
        if (self.running) return error.AgentBusy;
        if (self.pending() != 0) return error.PendingMessages;
    }

    /// Valid prompt guidance values. Injected clients do not advertise
    /// or receive a separate native reasoning-effort control.
    pub fn getAvailableThinkingLevels(_: *const AgentSession) []const []const u8 {
        return &resources.thinking_levels;
    }

    pub fn setThinkingLevel(self: *AgentSession, level: []const u8) !void {
        try self.ensureSwitchable();
        const stable = try resources.thinkingLevel(level);
        if (std.mem.eql(u8, stable, self.thinking_level)) return;
        // Always rebuild from the immutable base, never from an older hint.
        const next = try guidedPrompt(self.gpa, self.base_system, stable);
        if (self.guided_system) |old| self.gpa.free(old);
        self.guided_system = next;
        self.config.system_prompt = next orelse self.base_system;
        self.thinking_level = stable;
    }

    pub fn cycleThinkingLevel(self: *AgentSession, direction: CycleDirection) ![]const u8 {
        const levels = self.getAvailableThinkingLevels();
        for (levels, 0..) |level, i| {
            if (!std.mem.eql(u8, self.thinking_level, level)) continue;
            const next = switch (direction) {
                .next => (i + 1) % levels.len,
                .previous => (i + levels.len - 1) % levels.len,
            };
            try self.setThinkingLevel(levels[next]);
            return self.thinking_level;
        }
        return error.InvalidThinkingLevel;
    }

    /// Borrowed until model replacement or deinit. No declaration is null;
    /// an explicitly empty declaration has no selectable levels.
    pub fn getDeclaredThinkingLevels(self: *const AgentSession) ?[]const ThinkingLevel {
        return self.declared_thinking_levels;
    }

    fn selectableDeclaredThinkingLevels(self: *const AgentSession) ![]const ThinkingLevel {
        const levels = self.getDeclaredThinkingLevels() orelse return error.UndeclaredThinkingLevels;
        if (levels.len == 0) return error.NoDeclaredThinkingLevels;
        return levels;
    }

    pub fn setDeclaredThinkingLevel(self: *AgentSession, requested: ThinkingLevel) !void {
        try self.ensureSwitchable();
        const levels = try self.selectableDeclaredThinkingLevels();
        for (levels) |level| {
            if (level == requested) return self.setThinkingLevel(@tagName(level));
        }
        return error.UnsupportedDeclaredThinkingLevel;
    }

    /// Restore the bound model's existing declared guidance without rebinding.
    pub fn restoreDeclaredThinkingDefault(self: *AgentSession) !ThinkingLevel {
        try self.ensureSwitchable();
        const level = self.declared_thinking_default orelse return error.NoDeclaredThinkingDefault;
        try self.setDeclaredThinkingLevel(level);
        return level;
    }

    pub fn cycleDeclaredThinkingLevel(self: *AgentSession, direction: CycleDirection) !ThinkingLevel {
        try self.ensureSwitchable();
        const levels = try self.selectableDeclaredThinkingLevels();
        var index: usize = if (direction == .next) 0 else levels.len - 1;
        for (levels, 0..) |level, i| {
            if (!std.mem.eql(u8, @tagName(level), self.thinking_level)) continue;
            index = switch (direction) {
                .next => (i + 1) % levels.len,
                .previous => (i + levels.len - 1) % levels.len,
            };
            break;
        }
        const selected = levels[index];
        try self.setThinkingLevel(@tagName(selected));
        return selected;
    }

    /// Keep the transcript and explicit session policy. Future prompts
    /// send the active history to the newly supplied client. No network
    /// probe, prompt or charge is triggered by this operation itself.
    pub fn setModel(self: *AgentSession, model: Model) !void {
        try self.ensureSwitchable();
        var next = std.heap.ArenaAllocator.init(self.gpa);
        errdefer next.deinit();
        const selected = try model.owned(next.allocator());
        // Final fallible step; model and guidance must change together.
        if (selected.thinking_level) |level| try self.setThinkingLevel(level);
        var cfg = self.config;
        cfg.provider = selected.provider;
        cfg.model = selected.model;
        cfg.api = selected.api;
        cfg.price_book = if (selected.cost) |rates|
            .{ .rates = rates, .source = .local, .image_output_rate = selected.image_output_rate }
        else
            null;
        cfg.compaction = selected.context_budget.apply(self.base_compaction, selected.model_window);
        cfg.model_blocks_images = !selected.supports_images;
        // Never replay provider-private bytes across injected clients,
        // even when their public provider/API/model identities coincide.
        // Discard only after validating the replacement in full.
        for (self.store.session.entries.items) |*entry| {
            if (entry.continuation) |bytes| {
                self.gpa.free(bytes);
                entry.continuation = null;
            }
        }
        self.config = cfg;
        self.client = selected.client;
        self.declared_thinking_levels = selected.declared_thinking_levels;
        self.declared_thinking_default = selected.declaredThinkingDefault();
        self.model_memory.deinit();
        self.model_memory = next;
    }

    /// Replace the in-memory cycling order, not the active model. The owner
    /// keeps the clients alive; all descriptors and rate tiers are copied.
    pub fn setScopedModels(self: *AgentSession, models: []const Model) !void {
        try self.ensureSwitchable();
        var next: ?Scope = if (models.len == 0) null else try Scope.init(self.gpa, models);
        if (next) |*scope| scope.stamp = scope_stamp_issuer.issue();
        if (self.scope) |*old| old.memory.deinit();
        self.scope = next;
    }

    /// Borrowed until scope replacement or deinit. Never exposes callbacks.
    pub fn getScopedModels(self: *const AgentSession) []const ModelIdentity {
        return if (self.scope) |scope| scope.ids else &.{};
    }

    /// Copy the registered public identities only, with no client or pricing data.
    /// Capture and selection both use the usual single owner of this session.
    pub fn snapshotScopedModels(self: *const AgentSession, allocator: Allocator) !ScopedModelSnapshot {
        if (self.running) return error.AgentBusy;
        const scope = self.scope orelse return error.NoScopedModels;
        const stamp = scope.stamp orelse return error.ScopedModelSnapshotsExhausted;
        var memory = std.heap.ArenaAllocator.init(allocator);
        errdefer memory.deinit();
        const a = memory.allocator();
        const rows = try a.alloc(ModelIdentity, scope.ids.len);
        for (rows, scope.ids) |*row, source| {
            row.* = .{
                .provider = try a.dupe(u8, source.provider),
                .model = try a.dupe(u8, source.model),
                .api = try a.dupe(u8, source.api),
            };
        }
        return .{ .rows = rows, .stamp = stamp, .memory = memory };
    }

    pub fn currentModel(self: *const AgentSession) ?ModelIdentity {
        return .{
            .provider = self.config.provider orelse return null,
            .model = self.config.model orelse return null,
            .api = self.config.api orelse return null,
        };
    }

    /// Bind the exact provider/API/model tuple previously registered by the owner.
    /// The returned active identity is borrowed until model replacement or deinit.
    pub fn selectScopedModel(self: *AgentSession, requested: ModelIdentity) !ModelIdentity {
        try self.ensureSwitchable();
        const scope = self.scope orelse return error.NoScopedModels;
        for (scope.ids, scope.models) |identity, model| {
            if (!identity.eql(requested)) continue;
            try self.setModel(model);
            return self.currentModel().?;
        }
        return error.UnknownScopedModel;
    }

    /// Resolve one captured row only while the same owner scope is current.
    pub fn selectScopedModelFromSnapshot(self: *AgentSession, snapshot: *const ScopedModelSnapshot, index: usize) !ModelIdentity {
        try self.ensureSwitchable();
        const scope = self.scope orelse return error.StaleScopedModelSnapshot;
        const stamp = scope.stamp orelse return error.StaleScopedModelSnapshot;
        if (stamp != snapshot.stamp) return error.StaleScopedModelSnapshot;
        if (index >= snapshot.rows.len or index >= scope.ids.len) return error.InvalidScopedModelRow;
        const requested = scope.ids[index];
        if (!requested.eql(snapshot.rows[index])) return error.StaleScopedModelSnapshot;
        return self.selectScopedModel(requested);
    }

    /// Switch only to a client explicitly supplied by the owner. Returns
    /// null if cycling has no alternative; never prompts or probes a model.
    pub fn cycleModel(self: *AgentSession, direction: CycleDirection) !?ModelIdentity {
        try self.ensureSwitchable();
        const scope = self.scope orelse return null;
        const index = scope.adjacent(self.currentModel(), direction) orelse return null;
        try self.setModel(scope.models[index]);
        return self.currentModel();
    }

    pub fn getGrantedTools(self: *const AgentSession) ToolSet {
        return self.granted_tools;
    }

    /// The exact active schema array supplied to the model adapter. No
    /// calls are made. The caller frees the bytes with the same allocator.
    pub fn toolSchemasJson(self: *const AgentSession, allocator: Allocator) ![]u8 {
        if (self.running) return error.AgentBusy;
        return agent.toolSchemasJson(allocator, self.config.tool_filter);
    }

    /// Schemas for the original read-only grants, including currently
    /// inactive tools. This only copies metadata. It does not advertise,
    /// enable or run tools. Free the result with the supplied allocator.
    pub fn grantedToolSchemasJson(self: *const AgentSession, allocator: Allocator) ![]u8 {
        if (self.running) return error.AgentBusy;
        var names: [@typeInfo(ReadTool).@"enum".fields.len][]const u8 = undefined;
        var filter = self.config.tool_filter;
        filter.allow = toolNames(&names, self.granted_tools);
        return agent.toolSchemasJson(allocator, filter);
    }

    pub fn getActiveTools(self: *const AgentSession) ToolSet {
        return self.active_tools;
    }

    /// Only narrow or restore the read-tool grants from Options.tools.
    /// An empty slice disables every tool. Never mutate policy on failure.
    pub fn setActiveTools(self: *AgentSession, requested: []const ReadTool) !void {
        try self.ensureSwitchable();
        const selected = toolSet(requested);
        if (!selected.subsetOf(self.granted_tools)) return error.ToolNotGranted;
        self.config.tool_filter.allow = toolNames(self.tool_names, selected);
        self.active_tools = selected;
    }

    pub fn setAutoCompaction(self: *AgentSession, enabled: bool) !void {
        try self.ensureSwitchable();
        self.config.auto_compact = enabled;
    }

    pub fn setStreaming(self: *AgentSession, enabled: bool) !void {
        try self.ensureSwitchable();
        self.config.stream = enabled;
    }

    pub fn selectLeaf(self: *AgentSession, entry_id: []const u8) !void {
        try self.ensureSwitchable();
        const changed = if (self.store.session.lastEntryId()) |old| !std.mem.eql(u8, old, entry_id) else true;
        try self.store.selectLeaf(self.io, entry_id);
        if (changed) self.observeCommitted(.tree_moved);
    }

    /// Compare the exact current physical ancestry and one exact held ID.
    /// Use checkpointActiveHistory; a partial page cursor may not cover
    /// the complete current tree. A captured empty root has no active rows.
    /// No search, selection, copying, file check, or external-writer claim.
    pub fn compareActiveStoredBranch(self: *AgentSession, checkpoint: ActiveHistoryCheckpoint, target_entry_id: []const u8) !StoredBranchComparison {
        try self.ensureSwitchable();
        const stamp = self.history_selection_stamp orelse return error.StaleActiveHistoryCheckpoint;
        const session = &self.store.session;
        if (checkpoint.stamp != stamp or checkpoint.rows_before != session.entries.items.len)
            return error.StaleActiveHistoryCheckpoint;
        const active = try StoredBranchComparison.Walk.inspect(session, session.lastEntryId(), false);
        if (checkpoint.ordinal != active.tip) return error.StaleActiveHistoryCheckpoint;
        if (target_entry_id.len == 0) return error.UnknownEntry;
        const target = try StoredBranchComparison.Walk.inspect(session, target_entry_id, true);
        return StoredBranchComparison.compare(session, active, target);
    }

    /// Select the empty root of the same tree without opening an editor
    /// draft or creating a session. A checkpoint must match the current
    /// owner, physical tip and row count; it is not a saved-file lock.
    /// Take a fresh capture; a page continuation may not cover all rows.
    /// All stored rows and the existing Store policy remain unchanged.
    /// An admitted change can be vetoed by the existing tree preflight.
    /// Returns false if this exact selection is already at the root.
    pub fn selectEmptyRootAtCheckpoint(self: *AgentSession, checkpoint: ActiveHistoryCheckpoint) !bool {
        try self.ensureSwitchable();
        const stamp = self.history_selection_stamp orelse return error.StaleActiveHistoryCheckpoint;
        const session = &self.store.session;
        if (checkpoint.stamp != stamp or checkpoint.rows_before != session.entries.items.len)
            return error.StaleActiveHistoryCheckpoint;
        const tip = try activeHistoryTipOrdinal(session);
        if (checkpoint.ordinal != tip) return error.StaleActiveHistoryCheckpoint;
        if (session.foreign_source) return error.ReadOnlyImport;
        if (tip == null) return false;

        try self.checkNativeSessionPreflight(.tree);
        try self.store.resetLeaf(self.io);
        self.observeCommitted(.tree_moved);
        return true;
    }

    /// Compute the Pi-style tree target without changing the session.
    /// Nothing is submitted. Deinitialize the returned snapshot.
    pub fn previewTreeNavigation(self: *AgentSession, allocator: Allocator, entry_id: []const u8) !TreeNavigation {
        try self.ensureSwitchable();
        return TreeNavigation.plan(allocator, &self.store.session, entry_id);
    }

    /// Prepare the existing navigation preview, bound to the exact
    /// structural selection and owner. Ordinary preview stays unbound.
    pub fn prepareTreeNavigation(self: *AgentSession, allocator: Allocator, entry_id: []const u8) !PreparedTreeNavigation {
        try self.ensureSwitchable();
        const session = &self.store.session;
        const inputs = try PreparedTreeInputs.inspect(session, entry_id);
        var review = try TreeNavigation.plan(allocator, session, entry_id);
        errdefer review.deinit();
        const origin = try self.checkpointActiveHistory();
        return .{
            .preview = review,
            .origin = origin,
            .origin_sequence = session.next_seq,
            .target_ordinal = inputs.target,
        };
    }

    /// Apply only the exact reviewed structural action. Stale views and
    /// altered review fields are refused; no draft is submitted.
    pub fn commitPreparedTreeNavigation(self: *AgentSession, prepared: *const PreparedTreeNavigation) !void {
        try self.ensureSwitchable();
        const stamp = self.history_selection_stamp orelse return error.StalePreparedTreeNavigation;
        if (stamp != prepared.origin.stamp) return error.StalePreparedTreeNavigation;

        const session = &self.store.session;
        if (session.entries.items.len != prepared.origin.rows_before or session.next_seq != prepared.origin_sequence or
            prepared.target_ordinal >= session.entries.items.len)
            return error.StalePreparedTreeNavigation;
        const physical = &session.entries.items[prepared.target_ordinal];
        if (prepared.preview.target_id.len > PreparedTreeInputs.max_identifier_bytes or
            !std.mem.eql(u8, physical.id, prepared.preview.target_id))
            return error.StalePreparedTreeNavigation;
        const inputs = try PreparedTreeInputs.inspect(session, physical.id);
        if (inputs.active != prepared.origin.ordinal or inputs.target != prepared.target_ordinal)
            return error.StalePreparedTreeNavigation;

        var canonical = try TreeNavigation.plan(self.gpa, session, physical.id);
        defer canonical.deinit();
        if (!canonical.matchesReview(&prepared.preview)) return error.StalePreparedTreeNavigation;
        try self.applyTreeNavigation(&canonical);
    }

    /// Recompute the plan and persist the new branch position. A user
    /// or custom target becomes an unsent draft, *not* model input.
    /// No model call or branch summary. An explicitly declared host may veto
    /// a changed selection; the separate tree-moved marker follows commit.
    pub fn navigateTree(self: *AgentSession, allocator: Allocator, entry_id: []const u8) !TreeNavigation {
        var move = try self.previewTreeNavigation(allocator, entry_id);
        errdefer move.deinit();
        try self.applyTreeNavigation(&move);
        return move;
    }

    fn applyTreeNavigation(self: *AgentSession, move: *const TreeNavigation) !void {
        const changed = !TreeNavigation.sameOptionalText(move.previous_leaf, move.new_leaf);
        // A pathless same-parent edit only returns the owned draft.
        // Keep the existing Store check for a persisted owner.
        if (!changed and move.editor_text != null and self.store.path == null) return;
        if (changed) try self.checkNativeSessionPreflight(.tree);
        if (move.new_leaf) |next| {
            if (move.editor_text == null and !changed) return;
            try self.store.selectLeaf(self.io, next);
        } else {
            try self.store.resetLeaf(self.io);
        }
        if (changed) self.observeCommitted(.tree_moved);
    }

    /// Start a new tree with a generated ID. The client, working directory
    /// and explicit tool policy are not session data and stay unchanged.
    pub fn newSession(self: *AgentSession) !void {
        try self.ensureSwitchable();
        try self.store.switchTo(self.io, .{ .fresh = self.cwd });
        self.observeCommitted(.created);
    }

    /// Copy the whole tree, including alternative branches.
    pub fn cloneSession(self: *AgentSession) !void {
        try self.ensureSwitchable();
        try self.store.switchTo(self.io, .clone);
        self.observeCommitted(.cloned);
    }

    /// Select a new copy of only one owned ancestry. The active branch and
    /// an exact entry even at the current physical tip are distinct choices.
    /// Empty is explicit. Existing storage settings and the client stay.
    pub fn copyBranch(self: *AgentSession, selection: BranchCopySelection) !void {
        try self.ensureSwitchable();
        const plan: struct {
            tip: ?[]const u8,
            destination: agent.session.Store.Destination,
            event: NativeSessionChange,
        } = switch (selection) {
            .active => .{
                .tip = self.store.session.lastEntryId() orelse return error.EmptySession,
                .destination = .clone_active,
                .event = .cloned,
            },
            .inclusive_entry => |id| .{
                .tip = id,
                .destination = .{ .branch = id },
                .event = .forked,
            },
            .empty_root => .{ .tip = null, .destination = .{ .branch = null }, .event = .forked },
        };
        try boundBranchCopy(&self.store.session, plan.tip);
        if (selection == .inclusive_entry) try self.checkNativeSessionPreflight(.fork_branch);
        try self.store.switchTo(self.io, plan.destination);
        self.observeCommitted(plan.event);
    }

    /// Copy ancestors up to (but not including) the selected user message.
    /// Return its literal text for review. Free with allocator. Nothing is sent.
    /// An opted-in host may veto before the draft is copied or the Store runs.
    pub fn forkBefore(self: *AgentSession, allocator: Allocator, entry_id: []const u8) ![]u8 {
        try self.ensureSwitchable();
        const entry = self.store.session.entry(entry_id) orelse return error.UnknownEntry;
        if (entry.kind == .summary or !std.mem.eql(u8, entry.role, "user")) return error.NotUserMessage;
        try self.checkNativeSessionPreflight(.{ .fork_before = entry.parent_id });
        const draft = try allocator.dupe(u8, entry.content);
        errdefer allocator.free(draft);
        try self.store.switchTo(self.io, .{ .branch = entry.parent_id });
        self.observeCommitted(.forked);
        return draft;
    }

    /// Snapshots saved headers only. A session that has not been written
    /// yet is not listed. This does not validate the remainder of each file.
    pub fn listSessions(self: *AgentSession, allocator: Allocator) !SessionList {
        if (self.running) return error.AgentBusy;
        if (self.store.path == null) return error.PersistenceDisabled;
        return .{
            .allocator = allocator,
            .entries = try agent.session.listSessionsForCwd(allocator, self.io, self.store.dir, self.cwd),
        };
    }

    /// Explicitly read saved transcripts in the current project. Returns a
    /// caller-owned snapshot; check skipped/truncated and call deinit().
    pub fn searchSessions(self: *AgentSession, allocator: Allocator, opts: SearchOptions) !SearchResults {
        if (self.running) return error.AgentBusy;
        if (self.store.path == null) return error.PersistenceDisabled;
        return agent.discovery.search(allocator, self.io, self.store.dir, self.cwd, opts);
    }

    /// Only exact native IDs in the directory supplied at creation. Do not
    /// interpret an ID as a path or prefix, or create a new file on a miss.
    pub fn switchSession(self: *AgentSession, id: []const u8) !void {
        try self.ensureSwitchable();
        if (self.store.path == null) return error.PersistenceDisabled;
        try agent.session.validateSessionId(id);
        try self.store.save(self.io);
        var next = try agent.session.Store.open(self.gpa, self.io, self.cwd, self.store.dir, .{ .session_id = id });
        errdefer next.deinit();
        if (!next.exists) return error.SelectedSessionNotFound;
        const changed = !std.mem.eql(u8, self.store.session.id, next.session.id);
        self.store.deinit();
        self.store = next;
        if (changed) {
            self.observeCommitted(.switched);
        } else {
            // A same-ID reopen still replaced the owned tree.
            self.history_selection_stamp = null;
        }
    }

    /// Explicitly select an already saved native ID without saving either
    /// session or discarding unsaved work. False means the same fresh file.
    pub fn switchSessionWithoutSaving(self: *AgentSession, id: []const u8) !bool {
        try self.ensureSwitchable();
        if (self.store.path == null) return error.PersistenceDisabled;
        const changed = !std.mem.eql(u8, self.store.session.id, id);
        const replaced = try self.store.resumeIdWithoutSave(self.io, self.cwd, id);
        if (replaced) {
            if (changed) {
                self.observeCommitted(.switched);
            } else {
                self.history_selection_stamp = null;
            }
        }
        return replaced;
    }

    /// Switch to a copy with a generated ID. This never calls the model
    /// or follows paths in the archive. A persistent session saves the
    /// selected history in its configured directory. Future turns send
    /// active context to the existing client: review untrusted text first.
    pub fn importJsonl(self: *AgentSession, bytes: []const u8, view: ArchiveView) !void {
        try self.ensureSwitchable();
        var loaded = try agent.Session.parseArchive(self.gpa, bytes, view);
        defer loaded.deinit();
        // Saving an imported header as-is could make its transcript show
        // up in another project's next implicit continuation.
        const local = try self.gpa.dupe(u8, self.cwd);
        self.gpa.free(loaded.cwd);
        loaded.cwd = local;
        try self.store.switchTo(self.io, .{ .archive = &loaded });
        self.observeCommitted(.imported);
    }

    /// Read exactly expected_len caller-supplied bytes and verify EOF before
    /// using importJsonl with its existing view, persistence and notifications.
    /// A short archive or trailing byte below the cap is ArchiveLengthMismatch;
    /// a declared or observed byte beyond the 32 MiB cap is SessionTooLarge.
    /// InvalidArchiveReadCount means the reader reported more than its buffer.
    /// The reader may cancel or fail; it is not retained and no path is opened
    /// to acquire the source. Failure does not rewind the caller's reader.
    /// Do not move, destroy or mutate this owner during the synchronous read.
    pub fn importJsonlFromReader(self: *AgentSession, reader: ArchiveReader, expected_len: usize, view: ArchiveView) !void {
        if (self.running) return error.AgentBusy;
        try self.queue.requireIdleModes();
        try checkArchiveReaderBounds(expected_len, view);

        const a = self.gpa;
        const staged = collect: {
            // This is not a prompt or an Inbox activation. Call the source
            // outside queue locks, with same-owner admission fenced.
            self.running = true;
            self.reading_archive = true;
            defer {
                self.reading_archive = false;
                self.running = false;
            }
            break :collect try stageArchiveRead(a, reader, expected_len, view);
        };
        defer staged.deinit(a);
        try self.importJsonl(staged.bytes, staged.view);
    }

    /// A local projection. Null means no safe compaction was possible. Like
    /// stats(), the returned strings borrow the tree until the next mutation.
    pub fn compact(self: *AgentSession, options: agent.compaction.CompactOptions) !?agent.compaction.Result {
        try self.ensureSwitchable();
        const before = try self.contextUsage();
        const result = try agent.compaction.compactStored(&self.store, self.io, options, before.tokens);
        if (result != null) self.observeCommitted(.compacted);
        return result;
    }

    /// Review the existing local manual projection without mutating the
    /// session. Null means the old planner would not apply a projection.
    /// No bytes of history, generated summary or focus are returned.
    pub fn prepareManualCompaction(self: *AgentSession, allocator: Allocator, options: agent.compaction.CompactOptions) !?PreparedManualCompaction {
        try self.ensureSwitchable();
        var focus_buffer: [agent.compaction.manual_review_focus_limit]u8 = undefined;
        if (options.focus.len > focus_buffer.len) return error.InvalidCompactionFocus;
        const focus = focus_buffer[0..options.focus.len];
        @memcpy(focus, options.focus);
        var copied_options = options;
        copied_options.focus = focus;
        const session = &self.store.session;
        const proof = (try agent.compaction.ManualReviewProof.capture(allocator, session, copied_options)) orelse return null;
        errdefer proof.deinit();
        const originals = try session.originalActiveCursor();
        copied_options.focus = try allocator.dupe(u8, focus);
        errdefer allocator.free(copied_options.focus);
        const bound = try allocator.create(PreparedManualCompaction.OwnedSeal);
        errdefer allocator.destroy(bound);
        const origin = try self.checkpointActiveHistory();
        bound.* = .{
            .allocator = allocator,
            .proof = proof,
            .options = copied_options,
            .origin = origin,
            .sequence = session.next_seq,
            .originals = originals,
        };
        return .{ .preview = proof.numericPreview(), .seal = @ptrCast(bound) };
    }

    /// Revalidate the same local plan on the exact owning frontier before
    /// applying it through the old Store transaction. No new event or text.
    pub fn commitPreparedManualCompaction(self: *AgentSession, review: *const PreparedManualCompaction) !void {
        try self.ensureSwitchable();
        const bound = review.binding();
        const stamp = self.history_selection_stamp orelse return error.StalePreparedManualCompaction;
        const session = &self.store.session;
        if (stamp != bound.origin.stamp or session.next_seq != bound.sequence or
            session.entries.items.len != bound.origin.rows_before or
            !std.meta.eql(review.preview, bound.proof.numericPreview()))
            return error.StalePreparedManualCompaction;
        if (!try bound.proof.matches(session, bound.options)) return error.StalePreparedManualCompaction;
        const tip: ?usize = if (session.lastEntryId()) |id| blk: {
            break :blk session.index.get(id) orelse return error.InvalidSession;
        } else null;
        if (tip != bound.origin.ordinal) return error.StalePreparedManualCompaction;
        const originals = try session.originalActiveCursor();
        if (originals.tail != bound.originals.tail or originals.complete != bound.originals.complete)
            return error.StalePreparedManualCompaction;

        // The one-owner operation performs no user callback between the
        // recheck and the old transaction's preparation and save.
        if ((try self.compact(bound.options)) == null) return error.StalePreparedManualCompaction;
    }

    /// A bounded active-branch exchange, not a complete session backup.
    /// The caller owns the returned bytes and must free them with allocator.
    pub fn exportJsonl(self: *AgentSession, allocator: Allocator) ![]u8 {
        if (self.running) return error.AgentBusy;
        const now: i64 = @intCast(Io.Timestamp.now(self.io, .real).toMilliseconds());
        return @import("coding_agent/pi_archive.zig").render(allocator, &self.store.session, now);
    }

    /// Includes private inactive branches. For the active context only,
    /// use exportJsonl instead. The caller owns the returned slice.
    pub fn exportTreeJsonl(self: *AgentSession, allocator: Allocator) ![]u8 {
        if (self.running) return error.AgentBusy;
        const now: i64 = @intCast(Io.Timestamp.now(self.io, .real).toMilliseconds());
        return @import("coding_agent/pi_archive.zig").renderTree(allocator, &self.store.session, now);
    }

    /// Strict ordinary archive exchange for the exact current native branch.
    /// The checkpoint fences the selected ancestry, not the content of later
    /// metadata or any saved file. No redaction or inactive branch selection.
    /// Supply the archive fallback Unix time in milliseconds. The caller
    /// owns the byte slice and frees it with allocator.
    pub fn exportUnprojectedActiveBranchJsonl(self: *AgentSession, allocator: Allocator, checkpoint: ActiveHistoryCheckpoint, fallback_timestamp_ms: i64) ![]u8 {
        try self.ensureSwitchable();
        const stamp = self.history_selection_stamp orelse return error.StaleActiveHistoryCheckpoint;
        const session = &self.store.session;
        if (checkpoint.stamp != stamp or checkpoint.rows_before != session.entries.items.len)
            return error.StaleActiveHistoryCheckpoint;

        const selected = session.lastEntryId();
        var ancestry: PreparedTreeInputs.Scan = .{};
        const ordinal = try ancestry.verify(session, selected, false);
        if (checkpoint.ordinal != ordinal) return error.StaleActiveHistoryCheckpoint;
        const tip = selected orelse return error.NoActiveMessage;
        return @import("coding_agent/pi_archive.zig").renderUnprojectedBranch(allocator, session, fallback_timestamp_ms, tip);
    }

    pub fn exportHtml(self: *AgentSession, allocator: Allocator) ![]u8 {
        if (self.running) return error.AgentBusy;
        return @import("coding_agent/export_html.zig").exportHtml(allocator, &self.store.session);
    }
};

const Probe = struct {
    session: *AgentSession,
    deltas: usize = 0,
    tools_blocked: usize = 0,
    injected: bool = false,
    failed: bool = false,
    cancel: bool = false,

    fn receive(ctx: ?*anyopaque, value: Event) void {
        const self: *Probe = @ptrCast(@alignCast(ctx.?));
        if (value.kind == .text_delta) {
            self.deltas += 1;
            if (self.cancel and !self.session.abort()) self.failed = true;
        }
        if (value.kind == .tool_result and value.is_error) self.tools_blocked += 1;
        if (value.kind == .user and !self.cancel and !self.injected) {
            self.injected = true;
            self.session.followUp("last") catch {
                self.failed = true;
            };
            self.session.steer("first") catch {
                self.failed = true;
            };
            if (self.session.pending() != 2) self.failed = true;
            if (self.session.setActiveTools(&.{})) |_| {
                self.failed = true;
            } else |err| if (err != error.AgentBusy) {
                self.failed = true;
            }
            if (self.session.sendCustomMessage(.{ .custom_type = "note", .content = "hold", .display = false })) |_| {
                self.failed = true;
            } else |err| if (err != error.AgentBusy) {
                self.failed = true;
            }
            if (self.session.prompt("re-enter", null)) |result| {
                var unexpected = result;
                unexpected.deinit(self.session.gpa);
                self.failed = true;
            } else |err| if (err != error.AgentBusy) {
                self.failed = true;
            }
        }
    }
};

test "embedded session streams, drains steering before follow-ups and rejects unadvertised tools" {
    const gpa = std.testing.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(gpa,
        \\[{"expect":{"tools":[],"last_contains":"/help @not-a-file"},
        \\  "tool_calls":[{"id":"a","name":"write","arguments":{}}]},
        \\ {"chunks":["ok","!"],"expect":{"roles":["assistant","tool","user"],"last_contains":"first"}},
        \\ {"content":"done","usage":{"input":40,"output":1},"expect":{"last_contains":"last"}}]
    );
    defer mock.deinit(gpa);
    var session = try createAgentSession(gpa, std.testing.io, .{ .client = mock.client() });
    defer session.deinit();
    try std.testing.expectError(error.EmptyPrompt, session.prompt("\n", null));
    try std.testing.expectError(error.BinaryInputNotSupported, session.prompt("a\x00b", null));
    try std.testing.expectError(error.TurnAlreadyFinished, session.steer("late"));
    var probe = Probe{ .session = &session };
    var result = try session.prompt("/help @not-a-file", .{ .context = &probe, .receive = Probe.receive });
    defer result.deinit(gpa);
    try std.testing.expect(!probe.failed and probe.injected);
    try std.testing.expect(probe.deltas >= 3);
    try std.testing.expectEqual(1, probe.tools_blocked);
    try std.testing.expectEqual(3, result.turns);
    try std.testing.expectEqualStrings("done", result.final_text);
    try std.testing.expectEqual(41, (try session.contextUsage()).tokens);
    const stats = try session.stats();
    try std.testing.expectEqual(7, stats.totalMessages);
    var display = try session.transcript(gpa);
    defer display.deinit();
    try std.testing.expectEqual(7, display.rows.len);
    try std.testing.expectEqualStrings("done", display.rows[6].text.?);
    try std.testing.expect(display.rows[2].omitted == .tool and display.rows[2].text == null);
    try std.testing.expect(stats.sessionFile == null);
    try session.label("m1", "bookmark");
    try session.selectLeaf("m1");
    const json = try session.exportJsonl(gpa);
    defer gpa.free(json);
    const html = try session.exportHtml(gpa);
    defer gpa.free(html);
    try std.testing.expect(std.mem.indexOf(u8, json, "bookmark") != null);
    try std.testing.expect(std.mem.indexOf(u8, html, "bookmark") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "done") == null);
    const all = try session.exportTreeJsonl(gpa);
    defer gpa.free(all);
    try std.testing.expect(std.mem.indexOf(u8, all, "done") != null);
    try session.clearQueue();
}

test "SDK owns admitted prompt text before start and first compaction callbacks" {
    const t = std.testing;
    const a = t.allocator;
    const submitted = "original draft";
    const start_edit = "updated buffer";
    const compaction_edit = "current buffer";
    const OwnedPromptTextWitness = struct {
        editor: *[submitted.len]u8,
        client: ai.ModelClient,
        startup: usize = 0,
        prompt_starts: usize = 0,
        projection_starts: usize = 0,
        projections: usize = 0,
        ordinary_events: usize = 0,
        registered_events: usize = 0,
        user_events: usize = 0,
        chunks: usize = 0,
        done_events: usize = 0,
        model_attempts: usize = 0,
        saw_submitted_at_start: bool = false,
        saw_start_edit_at_compaction: bool = false,
        user_saw_submitted: bool = false,
        model_saw_submitted: bool = false,
        outcome: ?NativePromptOutcome = null,

        fn lifecycle(raw: ?*anyopaque, event: NativeLifecycleEvent) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (event.kind == .session_start) self.startup += 1;
        }

        fn activity(raw: ?*anyopaque, mark: NativePromptActivity) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (mark != .prompt_started) return;
            self.prompt_starts += 1;
            self.saw_submitted_at_start = std.mem.eql(u8, self.editor, submitted);
            @memcpy(self.editor, start_edit);
        }

        fn finished(raw: ?*anyopaque, outcome: NativePromptOutcome) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.outcome = outcome;
        }

        fn caller(raw: ?*anyopaque, event: Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.ordinary_events += 1;
            switch (event.kind) {
                .compaction_start => {
                    self.projection_starts += 1;
                    self.saw_start_edit_at_compaction = self.prompt_starts == 1 and std.mem.eql(u8, self.editor, start_edit);
                    @memcpy(self.editor, compaction_edit);
                },
                .compaction_end => {
                    if (!event.is_error and event.compaction != null) self.projections += 1;
                },
                .user => {
                    self.user_events += 1;
                    self.user_saw_submitted = std.mem.eql(u8, event.text, submitted);
                },
                .text_delta => self.chunks += 1,
                .done => self.done_events += 1,
                else => {},
            }
        }

        fn registered(raw: ?*anyopaque, _: Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.registered_events += 1;
        }

        fn complete(raw: *anyopaque, allocator: Allocator, messages: []const ai.ChatMessage, tools_json: []const u8) anyerror!ai.ModelResponse {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.model_attempts += 1;
            if (messages.len != 0) {
                const last = messages[messages.len - 1];
                self.model_saw_submitted = std.mem.eql(u8, last.role, "user") and std.mem.eql(u8, last.content, submitted);
            }
            return self.client.completeFn(self.client.ptr, allocator, messages, tools_json);
        }
    };

    var editor: [submitted.len]u8 = undefined;
    @memcpy(&editor, submitted);
    var mock = try ai.mock.MockModel.loadFromJson(a, "[{\"content\":\"local snapshot reply\",\"expect\":{\"tools\":[]}}]");
    defer mock.deinit(a);
    var witness: OwnedPromptTextWitness = .{ .editor = &editor, .client = mock.client() };
    var failure = t.FailingAllocator.init(a, .{});
    const owner_allocator = failure.allocator();
    var live = try createAgentSession(owner_allocator, t.io, .{
        .client = .{ .ptr = &witness, .completeFn = OwnedPromptTextWitness.complete },
        .id = "owned-prompt-text-fixture",
        .system = "fixture",
        .stream = true,
        .auto_compact = true,
        .compaction = .{ .context_window = 1024, .reserve_tokens = 64, .keep_recent_tokens = 8 },
        .native_extension = .{
            .id = "owned-prompt-text.fixture",
            .manifest = "{\"id\":\"owned-prompt-text.fixture\",\"version\":1,\"capability\":\"lifecycle-prompt-activity\"}",
            .context = &witness,
            .receive = OwnedPromptTextWitness.lifecycle,
            .observe_activity = OwnedPromptTextWitness.activity,
            .observe_prompt = OwnedPromptTextWitness.finished,
        },
    });
    defer live.deinit();
    const sub = try live.subscribe(.{ .context = &witness, .receive = OwnedPromptTextWitness.registered });
    const local: Listener = .{ .context = &witness, .receive = OwnedPromptTextWitness.caller };
    const stored = &live.store.session;
    const seed_rows = 12;
    for (0..seed_rows) |i| {
        const detail = if (i < 9) "historical " ++ "x" ** 3200 else "recent";
        const body = try std.fmt.allocPrint(a, "{d}:{s}", .{ i, detail });
        defer a.free(body);
        _ = try stored.appendMessage(stored.lastEntryId(), if ((i & 1) == 0) "user" else "assistant", body, null, null);
    }
    const forecast = switch (try live.forecastAutomaticCompaction(@intCast(agent.budget.pendingTokens(submitted, 0)))) {
        .would_project => |value| value,
        else => return error.ExpectedCompactionForecast,
    };
    const before = try live.checkpointActiveHistory();
    const queue_before = live.inspectPendingQueue(null).?;
    const next_before = stored.next_seq;
    const dirty_before = stored.dirty;

    const original_fail_at = failure.fail_index;
    failure.fail_index = failure.alloc_index;
    var refused = live.promptInputWithOutcome(.{ .text = &editor }, local);
    failure.fail_index = original_fail_at;
    defer refused.deinit(owner_allocator);
    try t.expect(std.meta.activeTag(refused) == .not_started and refused.not_started == error.OutOfMemory);
    try t.expect(failure.has_induced_failure);
    try t.expectEqualDeep(before, try live.checkpointActiveHistory());
    try t.expectEqualDeep(queue_before, live.inspectPendingQueue(null).?);
    try t.expectEqual(seed_rows, try live.getEntryCount());
    try t.expectEqual(next_before, stored.next_seq);
    try t.expectEqual(dirty_before, stored.dirty);
    try t.expectEqual(@as(usize, 1), live.observers.items.len);
    try t.expect(!live.state().running and !live.state().compacting);
    try t.expect(witness.startup == 1 and witness.outcome == null);
    try t.expect(witness.prompt_starts == 0 and witness.ordinary_events == 0 and witness.registered_events == 0 and witness.model_attempts == 0);
    try t.expectEqual(@as(usize, 0), mock.index);
    try t.expectEqualStrings(submitted, &editor);

    var result = try live.promptInput(.{ .text = &editor }, local);
    defer result.deinit(owner_allocator);
    try t.expectEqualStrings("local snapshot reply", result.final_text);
    try t.expectEqualStrings(compaction_edit, &editor);
    try t.expect(witness.prompt_starts == 1 and witness.saw_submitted_at_start and witness.saw_start_edit_at_compaction);
    try t.expect(witness.projection_starts == 1 and witness.projections == 1);
    try t.expect(witness.user_events == 1 and witness.user_saw_submitted and witness.chunks == 1 and witness.done_events == 1);
    try t.expect(witness.model_attempts == 1 and witness.model_saw_submitted and mock.index == 1);
    try t.expect(witness.registered_events == witness.ordinary_events and witness.outcome == .succeeded);
    const assistant = stored.entry(stored.lastEntryId().?).?;
    const user = stored.entry(assistant.parent_id.?).?;
    try t.expectEqualStrings("user", user.role);
    try t.expectEqualStrings(submitted, user.content);
    try t.expectEqual(seed_rows + 1 + forecast.retained + 2, try live.getEntryCount());
    try t.expect(!live.state().running and !live.state().compacting and live.pending() == 0 and live.store.path == null);
    try t.expect(live.unsubscribe(sub));
}

test "embedded compaction delivers catch-up steering only after the complete tool batch" {
    const a = std.testing.allocator;
    const Counter = struct {
        current: *AgentSession,
        abort_projection: bool,
        phase: enum { first_user, tool, start, end, steering, done } = .first_user,
        failed: bool = false,

        fn observe(raw: ?*anyopaque, event: Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            switch (event.kind) {
                .user => if (std.mem.eql(u8, event.text, "catch-up")) {
                    if (self.phase != .end or self.current.state().compacting) self.failed = true;
                    self.phase = .steering;
                } else {
                    if (self.phase != .first_user or !std.mem.eql(u8, event.text, "current request")) self.failed = true;
                    self.phase = .tool;
                },
                .tool_result => {
                    if (self.phase != .tool or !event.is_error or !std.mem.eql(u8, event.tool_call_id, "denied")) self.failed = true;
                    self.phase = .start;
                },
                .compaction_start => {
                    if (self.phase != .start or !self.current.state().compacting) self.failed = true;
                    self.current.steer("catch-up") catch {
                        self.failed = true;
                    };
                    if (self.current.pending() != 1) self.failed = true;
                    if (self.abort_projection and !self.current.abort()) self.failed = true;
                },
                .compaction_end => {
                    if (self.phase != .start or !self.current.state().compacting) self.failed = true;
                    if (self.abort_projection) {
                        if (!event.is_error or event.compaction != null or !std.mem.eql(u8, event.text, "Aborted")) self.failed = true;
                    } else {
                        if (event.is_error or event.compaction == null or event.compaction.?.activeMessages != 4) self.failed = true;
                    }
                    self.phase = .end;
                },
                .done => {
                    if (self.phase != .steering or self.current.pending() != 0 or self.current.state().compacting) self.failed = true;
                    self.phase = .done;
                },
                else => {},
            }
        }
    };
    for ([_]bool{ false, true }) |should_abort| {
        var mock = try ai.mock.MockModel.loadFromJson(a,
            \\[{"content":"historical answer"},
            \\ {"content":"tool round","usage":{"input":1100,"output":5},"expect":{"tools":[]},
            \\  "tool_calls":[{"id":"denied","name":"write","arguments":{"path":"must-not-be-created"}}]},
            \\ {"content":"done","usage":{"input":58,"output":4},
            \\  "expect":{"tools":[],"message_count":6,"roles":["user","assistant","tool","user"],"last_contains":"catch-up"}}]
        );
        defer mock.deinit(a);
        var session = try createAgentSession(a, std.testing.io, .{
            .client = mock.client(),
            .system = "fixture",
            .auto_compact = true,
            .compaction = .{ .context_window = 1024, .reserve_tokens = 64, .keep_recent_tokens = 8 },
        });
        defer session.deinit();
        var seeded = try session.prompt("historical " ++ "x" ** 1400, null);
        defer seeded.deinit(a);
        var probe = Counter{ .current = &session, .abort_projection = should_abort };
        const listener = Listener{ .context = &probe, .receive = Counter.observe };
        if (should_abort) {
            try std.testing.expectError(error.Aborted, session.prompt("current request", listener));
            try std.testing.expect(probe.phase == .end);
            try std.testing.expectEqual(5, (try session.contextUsage()).activeMessages);
        } else {
            var result = try session.prompt("current request", listener);
            defer result.deinit(a);
            try std.testing.expectEqual(2, result.turns);
            try std.testing.expectEqualStrings("done", result.final_text);
            try std.testing.expect(probe.phase == .done);
            try std.testing.expectEqual(6, (try session.contextUsage()).activeMessages);
            try std.testing.expectEqual(7, (try session.stats()).totalMessages);
        }
        try std.testing.expect(!probe.failed and !session.state().running and !session.state().compacting);
        try std.testing.expectEqual(0, session.pending());
    }
}

test "SDK abort at first compaction completion never admits the next user input" {
    const t = std.testing;
    const a = t.allocator;
    const input = "fictional input after preflight";
    const FirstCompactionAbortWitness = struct {
        owner: ?*AgentSession = null,
        client: ai.ModelClient,
        abort_at_commit: bool,
        starts: usize = 0,
        ends: usize = 0,
        user_events: usize = 0,
        done_events: usize = 0,
        attempts: usize = 0,
        abort_accepted: bool = false,
        committed: ?struct { rows: usize, next_id: u64 } = null,

        fn receive(raw: ?*anyopaque, event: Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const owner = self.owner.?;
            switch (event.kind) {
                .compaction_start => self.starts += 1,
                .compaction_end => {
                    self.ends += 1;
                    if (event.is_error or event.compaction == null) return;
                    self.committed = .{
                        .rows = owner.store.session.entries.items.len,
                        .next_id = owner.store.session.next_seq,
                    };
                    if (self.abort_at_commit) self.abort_accepted = owner.abort();
                },
                .user => self.user_events += 1,
                .done => self.done_events += 1,
                else => {},
            }
        }

        fn complete(raw: *anyopaque, allocator: Allocator, messages: []const ai.ChatMessage, tools_json: []const u8) anyerror!ai.ModelResponse {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.attempts += 1;
            return self.client.completeFn(self.client.ptr, allocator, messages, tools_json);
        }
    };

    for ([_]bool{ true, false }) |should_abort| {
        var local = try ai.mock.MockModel.loadFromJson(a, "[{\"content\":\"local fixture reply\",\"expect\":{\"tools\":[]}}]");
        defer local.deinit(a);
        var probe: FirstCompactionAbortWitness = .{ .client = local.client(), .abort_at_commit = should_abort };
        var live = try createAgentSession(a, t.io, .{
            .client = .{ .ptr = &probe, .completeFn = FirstCompactionAbortWitness.complete },
            .id = "first-compaction-abort-fixture",
            .system = "fixture",
            .stream = false,
            .auto_compact = true,
            .compaction = .{ .context_window = 1024, .reserve_tokens = 64, .keep_recent_tokens = 8 },
        });
        defer live.deinit();
        probe.owner = &live;
        const stored = &live.store.session;
        const seed_rows = 12;
        for (0..seed_rows) |i| {
            const detail = if (i < 9) "historical " ++ "x" ** 3200 else "recent";
            const body = try std.fmt.allocPrint(a, "{d}:{s}", .{ i, detail });
            defer a.free(body);
            _ = try stored.appendMessage(stored.lastEntryId(), if ((i & 1) == 0) "user" else "assistant", body, null, null);
        }
        const forecast = switch (try live.forecastAutomaticCompaction(@intCast(agent.budget.pendingTokens(input, 0)))) {
            .would_project => |value| value,
            else => return error.ExpectedCompactionForecast,
        };
        var outcome = live.promptInputWithOutcome(.{ .text = input }, .{ .context = &probe, .receive = FirstCompactionAbortWitness.receive });
        defer outcome.deinit(a);
        try t.expectEqual(@as(usize, 1), probe.starts);
        try t.expectEqual(@as(usize, 1), probe.ends);
        const committed = probe.committed orelse return error.ExpectedCommittedProjection;
        try t.expectEqual(seed_rows + 1 + forecast.retained, committed.rows);
        try t.expect(stored.entries.items[seed_rows].kind == .summary);
        try t.expect(std.mem.startsWith(u8, stored.entry("m1").?.content, "0:historical"));
        try t.expect(!live.state().running and !live.state().compacting and live.pending() == 0);

        if (should_abort) {
            try t.expect(probe.abort_accepted);
            try t.expectEqual(@as(std.meta.Tag(PromptCompletion), .aborted), std.meta.activeTag(outcome));
            try t.expectEqual(@as(usize, 0), probe.user_events);
            try t.expectEqual(@as(usize, 0), probe.done_events);
            try t.expectEqual(@as(usize, 0), probe.attempts);
            try t.expectEqual(@as(usize, 0), local.index);
            try t.expectEqual(committed.rows, try live.getEntryCount());
            try t.expectEqual(committed.next_id, stored.next_seq);

            try live.setAutoCompaction(false);
            var recovered = try live.prompt("explicit fictional recovery", null);
            defer recovered.deinit(a);
            try t.expectEqualStrings("local fixture reply", recovered.final_text);
            try t.expectEqualStrings("explicit fictional recovery", stored.entries.items[committed.rows].content);
        } else {
            switch (outcome) {
                .completed => |result| try t.expectEqualStrings("local fixture reply", result.final_text),
                else => return error.ExpectedCompletedPrompt,
            }
            try t.expectEqual(@as(usize, 1), probe.user_events);
            try t.expectEqual(@as(usize, 1), probe.done_events);
            try t.expectEqualStrings(input, stored.entries.items[committed.rows].content);
        }
        try t.expectEqual(@as(usize, 1), probe.attempts);
        try t.expectEqual(@as(usize, 1), local.index);
        try t.expectEqual(committed.rows + 2, try live.getEntryCount());
        try t.expectEqual(committed.next_id + 2, stored.next_seq);
        try t.expect(live.store.path == null and live.pending() == 0 and !live.state().running);
    }
}

test "embedded session can abort a delta, recover and reopen a named directory" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var mock = try ai.mock.MockModel.loadFromJson(gpa,
        \\[{"chunks":["one","two"]},
        \\ {"content":"recovered","expect":{"roles":["system","user"],"tools":["ls"]}},
        \\ {"content":"resumed","expect":{"roles":["system","user","assistant","user"]}}]
    );
    defer mock.deinit(gpa);
    const opts = Options{ .client = mock.client(), .directory = dir, .id = "example", .tools = &.{.ls} };
    {
        var session = try createAgentSession(gpa, io, opts);
        defer session.deinit();
        var probe = Probe{ .session = &session, .cancel = true };
        try std.testing.expectError(error.Aborted, session.prompt("interrupted", .{ .context = &probe, .receive = Probe.receive }));
        try std.testing.expectEqual(1, probe.deltas);
        try std.testing.expectEqual(0, (try session.stats()).totalMessages);
        var result = try session.prompt("second", null);
        defer result.deinit(gpa);
        try std.testing.expectEqualStrings("recovered", result.final_text);
    }
    var session = try createAgentSession(gpa, io, opts);
    defer session.deinit();
    var result = try session.prompt("third", null);
    defer result.deinit(gpa);
    try std.testing.expectEqualStrings("resumed", result.final_text);
    try std.testing.expectEqual(4, (try session.stats()).totalMessages);
}

test "SDK switches only to an exact current saved native session without saving on refusal" {
    const t = std.testing;
    const a = t.allocator;
    const Mark = struct {
        changes: usize = 0,
        fn lifecycle(_: ?*anyopaque, _: NativeLifecycleEvent) void {}
        fn committed(context: ?*anyopaque, event: NativeSessionChange) void {
            const marks: *@This() = @ptrCast(@alignCast(context.?));
            if (event == .switched) marks.changes += 1;
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(t.io, &dir_buf)];
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var marks: Mark = .{};
    var failure = t.FailingAllocator.init(a, .{});
    const own: Options = .{
        .client = mock.client(),
        .directory = dir,
        .cwd = dir,
        .id = "guarded-source",
        .native_extension = .{
            .id = "restore.fixture",
            .manifest = "{\"id\":\"restore.fixture\",\"version\":2,\"capabilities\":[\"lifecycle\",\"session-transitions\"]}",
            .context = &marks,
            .receive = Mark.lifecycle,
            .observe_session = Mark.committed,
        },
    };
    var live = try createAgentSession(failure.allocator(), t.io, own);
    defer live.deinit();
    try live.sendCustomMessage(.{ .custom_type = "seed", .content = "original selected row", .display = false });
    const source_path = try a.dupe(u8, live.store.path.?);
    defer a.free(source_path);
    const source_file = try Io.Dir.cwd().readFileAlloc(t.io, source_path, a, .limited(16 * 1024));
    defer a.free(source_file);

    var target = try createAgentSession(a, t.io, .{
        .client = mock.client(),
        .directory = dir,
        .cwd = dir,
        .id = "target.jsonl",
    });
    defer target.deinit();
    try target.sendCustomMessage(.{ .custom_type = "seed", .content = "exact target row", .display = false });
    const target_file = try Io.Dir.cwd().readFileAlloc(t.io, target.store.path.?, a, .limited(16 * 1024));
    defer a.free(target_file);

    var other_project = try createAgentSession(a, t.io, .{
        .client = mock.client(),
        .directory = dir,
        .cwd = "different-fictional-project",
        .id = "other-project",
    });
    defer other_project.deinit();
    try other_project.sendCustomMessage(.{ .custom_type = "seed", .content = "separate project", .display = false });

    const raw_header = try std.json.Stringify.valueAlloc(a, .{
        .type = "session",
        .version = 3,
        .id = "foreign-archive",
        .cwd = dir,
        .timestamp = "2026-01-01T00:00:00.000Z",
    }, .{});
    defer a.free(raw_header);
    const foreign_bytes = try std.fmt.allocPrint(a, "{s}\n", .{raw_header});
    defer a.free(foreign_bytes);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "foreign.jsonl", .data = foreign_bytes });

    live.store.session.entries.items[0].continuation = try failure.allocator().dupe(u8, "fictional in-memory marker");
    const marker = live.store.session.entries.items[0].continuation.?.ptr;
    try t.expect(!(try live.switchSessionWithoutSaving("guarded-source")));
    try t.expect(live.store.session.entries.items[0].continuation.?.ptr == marker);
    try t.expectEqual(@as(usize, 0), marks.changes);
    {
        live.running = true;
        defer {
            live.running = false;
        }
        live.queue.begin(1);
        defer live.queue.finish();
        try live.followUp("fictional pending input");
        try t.expectError(error.AgentBusy, live.switchSessionWithoutSaving("target.jsonl"));
    }
    try t.expectError(error.PendingMessages, live.switchSessionWithoutSaving("target.jsonl"));
    try live.clearQueue();
    try t.expectError(error.InvalidSessionId, live.switchSessionWithoutSaving("../target.jsonl"));
    try t.expectError(error.SelectedSessionNotFound, live.switchSessionWithoutSaving("target"));
    try t.expectError(error.SessionProjectMismatch, live.switchSessionWithoutSaving("other-project"));
    try t.expectError(error.ForeignSessionIdNeedsFork, live.switchSessionWithoutSaving("foreign-archive"));
    {
        const restore = failure.fail_index;
        failure.fail_index = failure.alloc_index;
        defer failure.fail_index = restore;
        try t.expectError(error.OutOfMemory, live.switchSessionWithoutSaving("target.jsonl"));
    }
    try t.expect(failure.has_induced_failure);
    try t.expectEqualStrings("guarded-source", live.state().session_id);
    try t.expectEqualStrings("m1", live.state().active_leaf.?);
    try t.expectEqual(@as(usize, 0), marks.changes);
    const untouched_source = try Io.Dir.cwd().readFileAlloc(t.io, source_path, a, .limited(16 * 1024));
    defer a.free(untouched_source);
    try t.expectEqualStrings(source_file, untouched_source);

    var stale = try createAgentSession(a, t.io, own);
    defer stale.deinit();
    {
        var update = try createAgentSession(a, t.io, own);
        defer update.deinit();
        try update.sendCustomMessage(.{ .custom_type = "advance", .content = "external fixture write", .display = true });
    }
    try t.expectError(error.SessionChanged, stale.switchSessionWithoutSaving("target.jsonl"));
    try t.expectError(error.SessionChanged, stale.switchSessionWithoutSaving("guarded-source"));
    try t.expectEqualStrings("m1", stale.state().active_leaf.?);

    const current_source = try Io.Dir.cwd().readFileAlloc(t.io, source_path, a, .limited(16 * 1024));
    defer a.free(current_source);
    try t.expect(!std.mem.eql(u8, source_file, current_source));
    var dirty = try createAgentSession(a, t.io, own);
    defer dirty.deinit();
    _ = try dirty.store.session.appendMessage("m2", "user", "unsaved recovery row", null, null);
    const dirty_tree = try dirty.store.session.toJsonl(a);
    defer a.free(dirty_tree);
    try t.expectError(error.GuardedSwitchDirtySource, dirty.switchSessionWithoutSaving("target.jsonl"));
    const dirty_after = try dirty.store.session.toJsonl(a);
    defer a.free(dirty_after);
    try t.expectEqualStrings(dirty_tree, dirty_after);
    try t.expect(dirty.store.session.dirty);
    try t.expectEqual(@as(usize, 0), marks.changes);

    var clean = try createAgentSession(a, t.io, own);
    defer clean.deinit();
    try t.expect(try clean.switchSessionWithoutSaving("target.jsonl"));
    try t.expectEqualStrings("target.jsonl", clean.state().session_id);
    try t.expectEqualStrings("exact target row", clean.store.session.entry("m1").?.content);
    try t.expect(!(try clean.switchSessionWithoutSaving("target.jsonl")));
    try t.expectEqual(@as(usize, 1), marks.changes);
    const source_after = try Io.Dir.cwd().readFileAlloc(t.io, source_path, a, .limited(16 * 1024));
    defer a.free(source_after);
    const target_after = try Io.Dir.cwd().readFileAlloc(t.io, target.store.path.?, a, .limited(16 * 1024));
    defer a.free(target_after);
    try t.expectEqualStrings(current_source, source_after);
    try t.expectEqualStrings(target_file, target_after);
    try t.expectEqual(@as(usize, 0), mock.index);
}

test "SDK no-save exact-ID replacement invalidates only the replaced history owner" {
    const t = std.testing;
    const a = t.allocator;
    const Mark = struct {
        transitions: usize = 0,

        fn lifecycle(_: ?*anyopaque, _: NativeLifecycleEvent) void {}

        fn committed(ctx: ?*anyopaque, _: NativeSessionChange) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.transitions += 1;
        }
    };
    const session_id = "same-public-id";
    const alternate_name = "guarded-empty-owner-fixture.jsonl";
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try tmp.dir.realPath(t.io, &dir_buf)];
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var marks: Mark = .{};
    var failure = t.FailingAllocator.init(a, .{});
    var live = try createAgentSession(failure.allocator(), t.io, .{
        .client = mock.client(),
        .directory = dir,
        .cwd = dir,
        .id = session_id,
        .native_extension = .{
            .id = "history.fixture",
            .manifest = "{\"id\":\"history.fixture\",\"version\":2,\"capabilities\":[\"lifecycle\",\"session-transitions\"]}",
            .context = &marks,
            .receive = Mark.lifecycle,
            .observe_session = Mark.committed,
        },
    });
    defer live.deinit();

    const original_path = try a.dupe(u8, live.store.path.?);
    defer a.free(original_path);
    const original_basename = std.fs.path.basename(original_path);
    const alternate_path = try std.fs.path.join(a, &.{ dir, alternate_name });
    defer a.free(alternate_path);
    try t.expect(!live.store.exists and !live.store.session.dirty);
    try t.expect(!std.mem.eql(u8, original_basename, alternate_name));
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, original_basename, .{}));

    const before = try live.checkpointActiveHistory();
    try t.expect(before.ordinal == null and before.rows_before == 0);
    try t.expectError(error.SelectedSessionNotFound, live.switchSessionWithoutSaving(session_id));
    try t.expectEqual(before.stamp, (try live.checkpointActiveHistory()).stamp);
    try t.expectEqualStrings(original_path, live.store.path.?);

    const supplied = try live.store.session.toJsonl(a);
    defer a.free(supplied);
    try tmp.dir.writeFile(t.io, .{ .sub_path = alternate_name, .data = supplied });
    {
        const restore_fail_index = failure.fail_index;
        failure.fail_index = failure.alloc_index;
        defer failure.fail_index = restore_fail_index;
        try t.expectError(error.OutOfMemory, live.switchSessionWithoutSaving(session_id));
    }
    try t.expect(failure.has_induced_failure);
    try t.expect(!live.store.exists);
    try t.expectEqualStrings(original_path, live.store.path.?);
    try t.expectEqual(before.stamp, (try live.checkpointActiveHistory()).stamp);
    {
        var still_owned = try live.getActiveEntriesSinceCheckpoint(a, before);
        defer still_owned.deinit();
        try t.expectEqual(@as(usize, 0), still_owned.entries.len);
    }
    try t.expectEqual(@as(usize, 0), marks.transitions);

    try t.expect(try live.switchSessionWithoutSaving(session_id));
    try t.expect(live.store.exists and !live.store.session.dirty);
    try t.expectEqualStrings(alternate_path, live.store.path.?);
    try t.expectEqualStrings(session_id, live.state().session_id);
    try t.expectEqual(@as(usize, 0), try live.getEntryCount());
    try t.expect(live.state().active_leaf == null);
    try t.expectEqual(@as(usize, 0), marks.transitions);
    var refuse_copy = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    try t.expectError(error.StaleActiveHistoryCheckpoint, live.getActiveEntriesSinceCheckpoint(refuse_copy.allocator(), before));
    try t.expect(!refuse_copy.has_induced_failure);

    const after = try live.checkpointActiveHistory();
    try t.expect(after.stamp != before.stamp);
    try t.expect(after.ordinal == null and after.rows_before == 0);
    try t.expect(!(try live.switchSessionWithoutSaving(session_id)));
    try t.expectEqual(after.stamp, (try live.checkpointActiveHistory()).stamp);
    var unchanged = try live.getActiveEntriesSinceCheckpoint(a, after);
    defer unchanged.deinit();
    try t.expectEqual(@as(usize, 0), unchanged.entries.len);
    try t.expectEqual(@as(usize, 0), marks.transitions);
    try t.expectEqual(@as(usize, 0), mock.index);
    try t.expectError(error.FileNotFound, tmp.dir.access(t.io, original_basename, .{}));
    const read_back = try tmp.dir.readFileAlloc(t.io, alternate_name, a, .limited(16 * 1024));
    defer a.free(read_back);
    try t.expectEqualStrings(supplied, read_back);
}

test "SDK in-memory audits own IDs and model labels without opening archived paths" {
    const t = std.testing;
    const a = t.allocator;
    const archive =
        \\{"type":"session","version":3,"id":"input","cwd":"archive-only"}
        \\{"type":"message","id":"a","parentId":null,"message":{"role":"assistant","content":"private","model":"first","usage":{"input":8,"output":2}}}
        \\{"type":"usage","id":"b","parentId":"a","model":"other","usage":{"input":30,"output":50}}
        \\{"type":"usage","id":"c","parentId":"a","model":"active","usage":{"input":4,"output":6}}
    ;
    const raw = try a.dupe(u8, archive);
    defer a.free(raw);
    var tree = try jsonlTree(a, raw);
    defer tree.deinit();
    var branches = try jsonlBranches(a, raw);
    defer branches.deinit();
    const total = try jsonlUsage(a, raw, null);
    try t.expectEqual(100, total.totals.tokens.total);
    try t.expectEqual(2, branches.entries.len);
    try t.expect(!branches.entries[0].active and branches.entries[1].active);
    var report = try jsonlUsageByModel(a, raw, branches.entries[1].entryId);
    defer report.deinit();
    try t.expectEqual(20, report.file.totals.tokens.total);
    try t.expectEqual(2, report.byModel.groups.len);
    try t.expectError(error.UnknownEntry, jsonlUsageByModel(a, raw, "missing"));
    @memset(raw, '?');
    try t.expectEqual(3, tree.entries.len);
    try t.expectEqualSlices(usize, &.{0}, try tree.childIndices(null));
    try t.expectEqualSlices(usize, &.{ 1, 2 }, try tree.childIndices(tree.indexOf("a").?));
    try t.expectEqualStrings("a", tree.entries[1].parentId.?);
    try t.expect(tree.entries[0].onActivePath and !tree.entries[1].onActivePath);
    try t.expect(tree.entries[2].active and tree.entries[2].onActivePath);
    try t.expectError(error.UnknownEntry, tree.childIndices(tree.entries.len));
    try t.expectEqualStrings("b", branches.entries[0].entryId);
    try t.expectEqualStrings("c", branches.entries[1].entryId);
    try t.expectEqualStrings("first", report.byModel.groups[0].model.?);
    try t.expectEqualStrings("active", report.byModel.groups[1].model.?);
}

test "SDK owns declared thinking controls without borrowing scope or changing legacy guidance" {
    const t = std.testing;
    const a = t.allocator;
    const DuringRun = struct {
        session: *AgentSession,
        cancel: bool = false,
        saw_user: bool = false,
        set_busy: bool = false,
        cycle_busy: bool = false,
        signalled: bool = false,

        fn receive(raw: ?*anyopaque, event: Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (event.kind != .user or self.saw_user) return;
            self.saw_user = true;
            self.session.setDeclaredThinkingLevel(.low) catch |err| {
                self.set_busy = err == error.AgentBusy;
            };
            _ = self.session.cycleDeclaredThinkingLevel(.next) catch |err| {
                self.cycle_busy = err == error.AgentBusy;
                if (self.cancel) {
                    self.signalled = self.session.abort();
                } else {
                    self.session.followUp("fictional queued message") catch return;
                    self.signalled = true;
                }
                return;
            };
        }
    };
    var mock = try ai.mock.MockModel.loadFromJson(a,
        \\[{"content":"fictional receipt","expect":{"system_contains":"Thinking level: high."}}]
    );
    defer mock.deinit(a);
    var session = try createAgentSession(a, t.io, .{
        .client = mock.client(),
        .stream = false,
        .max_turns = 1,
        .thinking_level = "max",
        .system = "Fictional base",
    });
    defer session.deinit();
    try t.expect(session.getDeclaredThinkingLevels() == null);
    try t.expectError(error.UndeclaredThinkingLevels, session.setDeclaredThinkingLevel(.off));
    try t.expectEqual(@as(usize, 7), session.getAvailableThinkingLevels().len);
    try t.expectEqualStrings("off", try session.cycleThinkingLevel(.next));
    try session.setThinkingLevel("max");

    var active_levels = [_]ThinkingLevel{ .high, .low };
    const model: Model = .{
        .client = mock.client(),
        .provider = "fixture",
        .model = "active",
        .api = "mock",
        .declared_thinking_levels = &active_levels,
    };
    try session.setModel(model);
    active_levels[0] = .off;
    try t.expectEqualSlices(ThinkingLevel, &.{ .high, .low }, session.getDeclaredThinkingLevels().?);

    var refused = model;
    refused.model = "refused";
    refused.thinking_level = "off";
    refused.declared_thinking_levels = &.{ .low, .low };
    try t.expectError(error.DuplicateDeclaredThinkingLevel, session.setModel(refused));
    var oversized = refused;
    oversized.declared_thinking_levels = &([_]ThinkingLevel{.off} ** 8);
    try t.expectError(error.TooManyDeclaredThinkingLevels, session.setModel(oversized));
    try t.expectError(error.UnsupportedDeclaredThinkingLevel, session.setDeclaredThinkingLevel(.max));
    try t.expectEqualStrings("active", session.currentModel().?.model);
    try t.expectEqualStrings("max", session.state().thinking_level);
    try t.expectEqual(.low, try session.cycleDeclaredThinkingLevel(.previous));
    try t.expectEqual(.high, try session.cycleDeclaredThinkingLevel(.next));
    try t.expectEqual(.low, try session.cycleDeclaredThinkingLevel(.next));
    try session.setDeclaredThinkingLevel(.high);

    var busy: DuringRun = .{ .session = &session };
    var response = try session.prompt("fictional request", .{ .context = &busy, .receive = DuringRun.receive });
    defer response.deinit(a);
    try t.expectEqualStrings("fictional receipt", response.final_text);
    try t.expect(busy.saw_user and busy.set_busy and busy.cycle_busy and busy.signalled);
    try t.expectEqual(@as(usize, 1), session.pending());
    try t.expectError(error.PendingMessages, session.setDeclaredThinkingLevel(.low));
    try t.expectError(error.PendingMessages, session.cycleDeclaredThinkingLevel(.next));
    try session.clearQueue();

    var aborting: DuringRun = .{ .session = &session, .cancel = true };
    try t.expectError(error.Aborted, session.prompt("cancel this fictional request", .{ .context = &aborting, .receive = DuringRun.receive }));
    try t.expect(aborting.saw_user and aborting.set_busy and aborting.cycle_busy and aborting.signalled);
    try t.expectEqual(@as(usize, 1), mock.index);
    try t.expectEqualStrings("high", session.state().thinking_level);

    var scoped_levels = [_]ThinkingLevel{ .minimal, .medium };
    var scoped = model;
    scoped.model = "scoped";
    scoped.declared_thinking_levels = &scoped_levels;
    try session.setScopedModels(&.{scoped});
    scoped_levels[0] = .xhigh;
    try t.expectError(error.DuplicateDeclaredThinkingLevel, session.setScopedModels(&.{refused}));
    try t.expectEqualStrings("scoped", (try session.cycleModel(.next)).?.model);
    try session.setScopedModels(&.{});
    try t.expectEqualSlices(ThinkingLevel, &.{ .minimal, .medium }, session.getDeclaredThinkingLevels().?);
    try t.expectEqual(.minimal, try session.cycleDeclaredThinkingLevel(.next));
    try t.expectEqual(.medium, try session.cycleDeclaredThinkingLevel(.previous));

    var unrestricted = model;
    unrestricted.model = "empty";
    unrestricted.declared_thinking_levels = &.{};
    try session.setModel(unrestricted);
    try t.expectEqual(@as(usize, 0), session.getDeclaredThinkingLevels().?.len);
    try t.expectError(error.NoDeclaredThinkingLevels, session.setDeclaredThinkingLevel(.off));
    try t.expectError(error.NoDeclaredThinkingLevels, session.cycleDeclaredThinkingLevel(.next));
    unrestricted.model = "undeclared";
    unrestricted.declared_thinking_levels = null;
    try session.setModel(unrestricted);
    try t.expect(session.getDeclaredThinkingLevels() == null);
    try t.expectEqualStrings("medium", session.state().thinking_level);
    try session.setThinkingLevel("xhigh");
    try t.expectEqualStrings("xhigh", session.state().thinking_level);
}

test "SDK restores only the bound declared guidance default without switching clients" {
    const t = std.testing;
    const a = t.allocator;
    var original_client = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer original_client.deinit(a);
    var replacement_client = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer replacement_client.deinit(a);
    var live = try createAgentSession(a, t.io, .{
        .client = original_client.client(),
        .id = "owned-guidance-default",
        .system = "fixture local guidance base",
    });
    defer live.deinit();

    try t.expectError(error.NoDeclaredThinkingDefault, live.restoreDeclaredThinkingDefault());
    var available = [_]ThinkingLevel{ .medium, .low };
    const first: Model = .{
        .client = original_client.client(),
        .provider = "fixture",
        .model = "bound",
        .api = "mock",
        .thinking_level = "medium",
        .declared_thinking_levels = &available,
        .model_window = 4096,
    };
    try live.setModel(first);
    const original_guidance = try a.dupe(u8, live.config.system_prompt);
    defer a.free(original_guidance);
    available[0] = .high;

    const stored = &live.store.session;
    const keep = try stored.append(.{
        .id = "",
        .parent_id = null,
        .role = "assistant",
        .content = "",
        .continuation = "fictional inert marker",
    });
    const retained_marker = stored.entry(keep).?.continuation.?.ptr;
    stored.dirty = false;
    try live.setDeclaredThinkingLevel(.low);
    try t.expectEqualStrings("low", live.state().thinking_level);

    const same_tuple: Model = .{
        .client = replacement_client.client(),
        .provider = first.provider,
        .model = first.model,
        .api = first.api,
        .thinking_level = "off",
        .declared_thinking_levels = &.{ .off, .max },
        .model_window = 8192,
    };
    try live.setScopedModels(&.{same_tuple});
    var duplicate = same_tuple;
    duplicate.declared_thinking_levels = &.{ .off, .off };
    try t.expectError(error.DuplicateDeclaredThinkingLevel, live.setModel(duplicate));
    try t.expect(live.client.ptr == first.client.ptr);
    try t.expectEqualStrings("low", live.state().thinking_level);
    {
        live.running = true;
        defer {
            live.running = false;
        }
        try t.expectError(error.AgentBusy, live.restoreDeclaredThinkingDefault());
    }
    try live.queue.push(.followUp, "fictional pending draft", false);
    try t.expectError(error.PendingMessages, live.restoreDeclaredThinkingDefault());
    try t.expectEqual(@as(usize, 1), live.pending());
    try live.clearQueue();

    try t.expectEqual(.medium, try live.restoreDeclaredThinkingDefault());
    try t.expectEqualStrings("medium", live.state().thinking_level);
    try t.expectEqualStrings(original_guidance, live.config.system_prompt);
    try t.expect(live.client.ptr == first.client.ptr);
    try t.expectEqual(@as(?usize, 4096), live.config.compaction.model_window);
    try t.expect(stored.entry(keep).?.continuation.?.ptr == retained_marker);
    try t.expectEqualStrings(keep, live.state().active_leaf.?);
    try t.expect(live.store.path == null and !stored.dirty);

    _ = try live.selectScopedModel(same_tuple.identity());
    try t.expect(live.client.ptr == same_tuple.client.ptr);
    try t.expect(stored.entry(keep).?.continuation == null);
    try live.setDeclaredThinkingLevel(.max);
    try t.expectEqual(.off, try live.restoreDeclaredThinkingDefault());
    try t.expectEqualStrings("off", live.state().thinking_level);
    try t.expectEqual(@as(?usize, 8192), live.config.compaction.model_window);

    var outside = same_tuple;
    outside.thinking_level = "high";
    try live.setModel(outside);
    try t.expectError(error.NoDeclaredThinkingDefault, live.restoreDeclaredThinkingDefault());
    try t.expectEqualStrings("high", live.state().thinking_level);
    outside.thinking_level = null;
    try live.setModel(outside);
    try t.expectError(error.NoDeclaredThinkingDefault, live.restoreDeclaredThinkingDefault());
    try t.expectEqualStrings("high", live.state().thinking_level);
    try t.expectEqual(@as(usize, 0), original_client.index);
    try t.expectEqual(@as(usize, 0), replacement_client.index);
}

test "SDK guidance is copied, non-stacking, reversible and follows scoped model switches" {
    const a = std.testing.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a,
        \\[{"content":"first","expect":{"system_contains":"BASE\n\nThinking level: low. Reason carefully at this depth.\n\nFACTS"}},
        \\ {"content":"second","expect":{"system_contains":"BASE\n\nThinking level: max. Reason carefully at this depth.\n\nFACTS"}},
        \\ {"content":"third","expect":{"system_contains":"BASE\n\nFACTS"}}]
    );
    defer mock.deinit(a);
    try std.testing.expectError(error.InvalidThinkingLevel, createAgentSession(a, std.testing.io, .{ .client = mock.client(), .thinking_level = "unknown" }));
    var raw = "low".*;
    var session = try createAgentSession(a, std.testing.io, .{
        .client = mock.client(),
        .system = "BASE",
        .context = "FACTS",
        .thinking_level = &raw,
        .provider = "test",
        .api = "api",
        .model = "one",
    });
    defer session.deinit();
    @memset(&raw, 'x');
    try std.testing.expectEqualStrings("low", session.state().thinking_level);
    try std.testing.expectEqual(7, session.getAvailableThinkingLevels().len);
    var first = try session.prompt("one", null);
    defer first.deinit(a);
    try session.setThinkingLevel("high");
    try session.setThinkingLevel("off");
    try std.testing.expectEqualStrings("BASE", session.config.system_prompt);
    try std.testing.expectEqualStrings("max", try session.cycleThinkingLevel(.previous));
    try std.testing.expectEqualStrings("off", try session.cycleThinkingLevel(.next));
    var level = "max".*;
    const model = Model{ .client = mock.client(), .model = "one", .provider = "test", .api = "api", .thinking_level = "off" };
    var other = model;
    other.model = "two";
    other.thinking_level = &level;
    try session.setScopedModels(&.{ model, other });
    @memset(&level, 'x');
    _ = try session.cycleModel(.next);
    try std.testing.expectEqualStrings("max", session.state().thinking_level);
    try std.testing.expectError(error.InvalidThinkingLevel, session.setThinkingLevel("bad"));
    try std.testing.expectError(error.InvalidThinkingLevel, session.setScopedModels(&.{other}));
    other.model = "invalid";
    try std.testing.expectError(error.InvalidThinkingLevel, session.setModel(other));
    try std.testing.expectEqualStrings("two", session.currentModel().?.model);
    var second = try session.prompt("two", null);
    defer second.deinit(a);
    _ = try session.cycleModel(.previous);
    try std.testing.expectEqualStrings("off", session.state().thinking_level);
    var third = try session.prompt("three", null);
    defer third.deinit(a);
    try std.testing.expectEqualStrings("third", third.final_text);
}

test "SDK explicit custom commit listener emits committed pairs only after successful save" {
    const t = std.testing;
    const a = t.allocator;
    const CustomCommitWitness = struct {
        const expected_kind = "commit-kind";
        const expected_content = "literal custom fixture";
        owner: *AgentSession,
        submitted_kind: []u8,
        submitted_content: []u8,
        subscription: ?Subscription = null,
        calls: usize = 0,
        ordinary_events: usize = 0,
        clean: bool = true,

        fn ordinary(raw: ?*anyopaque, _: Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.ordinary_events += 1;
        }

        fn delivery(raw: ?*anyopaque, event: CustomCommitEvent) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            self.check(event) catch {
                self.clean = false;
            };
        }

        fn check(self: *@This(), event: CustomCommitEvent) !void {
            const owner = self.owner;
            try t.expect(self.calls <= 2);
            try t.expect(if (self.calls == 1) event.kind == .message_start else event.kind == .message_end);
            try t.expect(owner.state().running and owner.reading_archive and !owner.queue.busy());
            if (owner.store.path != null) {
                try t.expect(owner.store.exists and !owner.store.session.dirty);
            } else {
                try t.expect(!owner.store.exists and owner.store.session.dirty);
            }
            try t.expectEqualStrings(event.entry_id, owner.state().active_leaf.?);
            const entry = owner.store.session.entry(event.entry_id) orelse return error.MissingCustomCommitFixture;
            try t.expectEqualStrings("custom", entry.role);
            try t.expectEqualStrings(expected_kind, event.message.custom_type);
            try t.expectEqualStrings(expected_content, event.message.content);
            try t.expect(event.message.display and entry.display);
            try t.expect(event.entry_id.ptr == entry.id.ptr);
            try t.expect(event.message.custom_type.ptr == entry.custom_type.?.ptr);
            try t.expect(event.message.content.ptr == entry.content.ptr);
            try t.expect(event.message.content.ptr != self.submitted_content.ptr);

            // The real saved fixture, not just a staged or in-memory row, is
            // already updated at each notification.
            if (owner.store.path) |path| {
                var persisted = try agent.session.Session.load(t.allocator, t.io, path);
                defer persisted.deinit();
                const saved = persisted.entry(event.entry_id) orelse return error.MissingSavedCustomFixture;
                try t.expectEqualStrings("custom", saved.role);
                try t.expectEqualStrings(event.message.custom_type, saved.custom_type.?);
                try t.expectEqualStrings(event.message.content, saved.content);
                try t.expectEqual(event.message.display, saved.display);
            }
            if (self.calls == 1) {
                @memset(self.submitted_kind, '!');
                @memset(self.submitted_content, '!');
            }

            const inventory = owner.inspectPendingQueue(null).?;
            try t.expectEqual(@as(usize, 0), owner.pending());
            try t.expectEqual(QueueMode.@"one-at-a-time", owner.queueMode(.steer));
            try t.expectError(error.AgentBusy, owner.prompt("nested fixture", null));
            try t.expectError(error.AgentBusy, owner.sendCustomMessage(.{ .custom_type = "nested", .content = "fixture", .display = true }));
            try t.expectError(error.AgentBusy, owner.setSessionName("nested fixture"));
            try t.expectError(error.DeferredCustomNotInLocalListener, owner.stageCustomMessageAfterRun(.{ .custom_type = "nested", .content = "fixture", .display = false }));
            try t.expectError(error.TurnAlreadyFinished, owner.steer("nested draft"));
            try t.expectError(error.AgentBusy, owner.clearQueue());
            try t.expectError(error.AgentBusy, owner.movePendingLane(.steer, .followUp));
            owner.setQueueMode(.steer, .all);
            try t.expectEqual(QueueMode.@"one-at-a-time", owner.queueMode(.steer));
            try t.expect(!owner.abort() and !owner.abortRetry());
            if (self.subscription) |key| try t.expect(!owner.unsubscribe(key));

            var all_drafts = try owner.takePendingQueue(t.allocator);
            defer all_drafts.deinit();
            var one_lane = try owner.takePendingTextDrafts(t.allocator, .steer);
            defer one_lane.deinit();
            var both_lanes = try owner.takePendingPlainTextDrafts(t.allocator);
            defer both_lanes.deinit();
            for ([_]*const QueueSnapshot{ &all_drafts, &one_lane, &both_lanes }) |snapshot| {
                try t.expect(snapshot.steering.len == 0 and snapshot.follow_up.len == 0);
            }
            try t.expectEqual(@as(usize, 0), owner.discardPendingLane(.steer));
            try t.expectEqualDeep(inventory, owner.inspectPendingQueue(null).?);
            try t.expect(!owner.queue.busy() and owner.pending() == 0);
            try t.expectEqualStrings(event.entry_id, owner.state().active_leaf.?);
            try t.expectEqualStrings(expected_content, event.message.content);
        }
    };

    var temporary = t.tmpDir(.{});
    defer temporary.cleanup();
    var path_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const directory = path_buffer[0..try temporary.dir.realPath(t.io, &path_buffer)];
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    const options: Options = .{ .client = mock.client(), .cwd = directory, .directory = directory, .id = "custom-commit-events" };
    var live = try createAgentSession(a, t.io, options);
    defer live.deinit();

    var kind = CustomCommitWitness.expected_kind.*;
    var content = CustomCommitWitness.expected_content.*;
    var witness: CustomCommitWitness = .{ .owner = &live, .submitted_kind = &kind, .submitted_content = &content };
    const listener: CustomCommitListener = .{ .context = &witness, .receive = CustomCommitWitness.delivery };
    const submitted: CustomMessage = .{ .custom_type = &kind, .content = &content, .display = true };
    {
        live.running = true;
        defer live.running = false;
        live.queue.begin(0);
        defer live.queue.finish();
        try live.followUp("existing queued fixture");
        try t.expectError(error.AgentBusy, live.sendCustomMessageWithCommitListener(submitted, listener));
    }
    const queued = live.inspectPendingQueue(null).?;
    try t.expectEqual(@as(usize, 1), live.pending());
    try t.expectError(error.PendingMessages, live.sendCustomMessageWithCommitListener(submitted, listener));
    try t.expectEqualDeep(queued, live.inspectPendingQueue(null).?);
    try t.expectEqual(@as(usize, 0), witness.calls);
    try t.expectEqual(@as(usize, 0), try live.getEntryCount());
    try live.clearQueue();

    const subscription = try live.subscribe(.{ .context = &witness, .receive = CustomCommitWitness.ordinary });
    witness.subscription = subscription;
    try live.sendCustomMessageWithCommitListener(submitted, listener);
    try t.expect(witness.clean and witness.calls == 2 and witness.ordinary_events == 0);
    try t.expectEqualStrings("!" ** CustomCommitWitness.expected_kind.len, &kind);
    try t.expectEqualStrings("!" ** CustomCommitWitness.expected_content.len, &content);
    try t.expect(!live.running and !live.reading_archive and !live.queue.busy());
    try t.expectEqual(@as(usize, 1), try live.getEntryCount());
    try t.expectEqualStrings("m1", live.state().active_leaf.?);

    var stale = try createAgentSession(a, t.io, options);
    defer stale.deinit();
    try live.sendCustomMessage(.{ .custom_type = "legacy", .content = "ordinary inert fixture", .display = false });
    try t.expectEqual(@as(usize, 2), try live.getEntryCount());
    try t.expect(witness.calls == 2 and witness.ordinary_events == 0);

    const memory_before = try stale.store.session.toJsonl(a);
    defer a.free(memory_before);
    const next_before = stale.store.session.next_seq;
    const dirty_before = stale.store.session.dirty;
    const basename = std.fs.path.basename(stale.state().session_file.?);
    const disk_before = try temporary.dir.readFileAlloc(t.io, basename, a, .limited(64 * 1024));
    defer a.free(disk_before);
    var refused_kind = CustomCommitWitness.expected_kind.*;
    var refused_content = CustomCommitWitness.expected_content.*;
    var refused: CustomCommitWitness = .{ .owner = &stale, .submitted_kind = &refused_kind, .submitted_content = &refused_content };
    const refused_listener: CustomCommitListener = .{ .context = &refused, .receive = CustomCommitWitness.delivery };
    try t.expectError(error.SessionChanged, stale.sendCustomMessageWithCommitListener(.{
        .custom_type = &refused_kind,
        .content = &refused_content,
        .display = true,
    }, refused_listener));
    const memory_after = try stale.store.session.toJsonl(a);
    defer a.free(memory_after);
    const disk_after = try temporary.dir.readFileAlloc(t.io, basename, a, .limited(64 * 1024));
    defer a.free(disk_after);
    try t.expectEqualStrings(memory_before, memory_after);
    try t.expectEqualStrings(disk_before, disk_after);
    try t.expectEqual(next_before, stale.store.session.next_seq);
    try t.expectEqual(dirty_before, stale.store.session.dirty);
    try t.expect(refused.calls == 0 and witness.calls == 2 and witness.ordinary_events == 0);
    try t.expect(!stale.running and !stale.reading_archive and !stale.queue.busy());
    try t.expectEqual(@as(usize, 0), mock.index);
    try t.expect(live.unsubscribe(subscription));

    var memory_only = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "custom-commit-memory" });
    defer memory_only.deinit();
    var memory_kind = CustomCommitWitness.expected_kind.*;
    var memory_content = CustomCommitWitness.expected_content.*;
    var memory_witness: CustomCommitWitness = .{ .owner = &memory_only, .submitted_kind = &memory_kind, .submitted_content = &memory_content };
    try memory_only.sendCustomMessageWithCommitListener(.{
        .custom_type = &memory_kind,
        .content = &memory_content,
        .display = true,
    }, .{ .context = &memory_witness, .receive = CustomCommitWitness.delivery });
    try t.expect(memory_witness.clean and memory_witness.calls == 2);
    try t.expect(memory_only.state().session_file == null and !memory_only.running and !memory_only.reading_archive);
    try t.expectEqual(@as(usize, 1), try memory_only.getEntryCount());
    try t.expectEqual(@as(usize, 0), mock.index);
}

test "SDK idle custom messages append atomically, copy input and never trigger the provider" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var mock = try ai.mock.MockModel.loadFromJson(a,
        \\[{"content":"ok","expect":{"roles":["system","user","user","user"],"last_contains":"only prompt"}}]
    );
    defer mock.deinit(a);
    const opts = Options{ .client = mock.client(), .id = "custom-idle", .directory = dir };
    var session = try createAgentSession(a, io, opts);
    defer session.deinit();
    var kind = "example:local".*;
    var text = "/not-a-command".*;
    const custom = CustomMessage{ .custom_type = &kind, .content = &text, .display = false };
    try session.sendCustomMessage(custom);
    @memset(&text, '!');
    @memset(&kind, '!');
    try std.testing.expectEqualStrings("m1", session.state().active_leaf.?);
    var stale = try createAgentSession(a, io, opts);
    defer stale.deinit();
    try session.sendCustomMessage(.{ .custom_type = "note", .content = "for review", .display = true });
    try std.testing.expectError(error.SessionChanged, stale.sendCustomMessage(custom));
    try std.testing.expectEqualStrings("m1", stale.state().active_leaf.?);
    try std.testing.expectEqual(1, (try stale.stats()).totalMessages);
    var resumed = try createAgentSession(a, io, opts);
    defer resumed.deinit();
    var raw = try resumed.getMessages(a);
    defer raw.deinit();
    try std.testing.expectEqual(2, raw.entries.len);
    try std.testing.expectEqualStrings("custom", raw.entries[0].role);
    try std.testing.expectEqualStrings("example:local", raw.entries[0].custom_type.?);
    try std.testing.expectEqualStrings("/not-a-command", raw.entries[0].content);
    try std.testing.expect(!raw.entries[0].display.? and raw.entries[1].display.?);
    try std.testing.expect(raw.entries[0].timestamp_ms != null);
    var projection = try resumed.transcript(a);
    defer projection.deinit();
    try std.testing.expect(projection.rows[0].text == null);
    try std.testing.expectEqualStrings("for review", projection.rows[1].text.?);
    try std.testing.expectError(error.NotUserMessage, resumed.forkBefore(a, "m1"));
    try std.testing.expectError(error.InvalidCustomType, resumed.sendCustomMessage(.{ .custom_type = "unsafe\x1b", .content = "ok", .display = true }));
    try std.testing.expectError(error.BinaryInputNotSupported, resumed.sendCustomMessage(.{ .custom_type = "type", .content = "no\x00", .display = false }));
    try std.testing.expectError(error.CustomMessageTooLarge, resumed.sendCustomMessage(.{ .custom_type = "type", .content = "x" ** 65537, .display = true }));
    try std.testing.expectEqualStrings("m2", resumed.state().active_leaf.?);
    var result = try resumed.prompt("only prompt", null);
    defer result.deinit(a);
    try std.testing.expectEqualStrings("ok", result.final_text);
    try std.testing.expectEqual(1, (try resumed.stats()).userMessages);
}

test "SDK stores owned literal blank custom messages through deferred settlement and reopen" {
    const t = std.testing;
    const a = t.allocator;
    const LiteralBlankCustomWitness = struct {
        owner: *AgentSession,
        editor: [4]u8 = .{ '\t', ' ', '\r', '\n' },
        submit_empty: bool,
        attempted: usize = 0,
        staged: bool = false,

        fn local(raw: ?*anyopaque, event: Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (event.kind != .user or self.attempted != 0) return;
            self.attempted += 1;
            const content: []const u8 = if (self.submit_empty) "" else &self.editor;
            const admitted = self.owner.stageCustomMessageAfterRun(.{
                .custom_type = if (self.submit_empty) "deferred-empty" else "deferred-space",
                .content = content,
                .display = self.submit_empty,
            }) catch return;
            self.staged = admitted == .staged;
            @memset(&self.editor, 'z');
        }
    };

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const directory = path_buffer[0..try tmp.dir.realPath(t.io, &path_buffer)];
    var mock = try ai.mock.MockModel.loadFromJson(a,
        \\[
        \\  {"content":"first mock reply","expect":{"tools":[],"last_contains":"first explicit prompt"}},
        \\  {"content":"second mock reply","expect":{"tools":[],"last_contains":"second explicit prompt"}}
        \\]
    );
    defer mock.deinit(a);
    const options: Options = .{ .client = mock.client(), .id = "literal-custom-fixture", .directory = directory, .tools = &.{} };
    var live = try createAgentSession(a, t.io, options);
    defer live.deinit();
    try live.sendCustomMessage(.{ .custom_type = "idle-empty", .content = "", .display = false });

    var stale = try createAgentSession(a, t.io, options);
    defer stale.deinit();
    var idle_editor = " \t\r\n".*;
    try live.sendCustomMessage(.{ .custom_type = "idle-space", .content = &idle_editor, .display = true });
    @memset(&idle_editor, 'x');

    const rejected_before = try stale.store.session.toJsonl(a);
    defer a.free(rejected_before);
    const stale_sequence = stale.store.session.next_seq;
    const stale_dirty = stale.store.session.dirty;
    try t.expectError(error.SessionChanged, stale.sendCustomMessage(.{ .custom_type = "stale-blank", .content = "\t", .display = true }));
    const rejected_after = try stale.store.session.toJsonl(a);
    defer a.free(rejected_after);
    try t.expectEqualStrings(rejected_before, rejected_after);
    try t.expectEqual(stale_sequence, stale.store.session.next_seq);
    try t.expectEqual(stale_dirty, stale.store.session.dirty);

    try t.expectError(error.InvalidCustomType, live.sendCustomMessage(.{ .custom_type = "", .content = "", .display = false }));
    try t.expectError(error.BinaryInputNotSupported, live.sendCustomMessage(.{ .custom_type = "nul", .content = " \x00", .display = false }));
    try t.expectError(error.BinaryInputNotSupported, live.sendCustomMessage(.{ .custom_type = "malformed", .content = "\xff", .display = true }));
    try t.expectError(error.CustomMessageTooLarge, live.sendCustomMessage(.{ .custom_type = "oversized", .content = " " ** (64 * 1024 + 1), .display = false }));
    try t.expectError(error.EmptyPrompt, live.prompt("", null));
    try t.expectError(error.EmptyPrompt, live.prompt("\t\n ", null));
    try t.expectError(error.EmptyPrompt, live.steer(""));
    try t.expectError(error.EmptyPrompt, live.followUp("\t\n "));
    try t.expectEqual(@as(usize, 0), mock.index);
    try t.expectEqual(@as(usize, 2), try live.getEntryCount());
    try t.expectEqual(@as(usize, 0), live.pending());

    for ([_]bool{ true, false }, [_][]const u8{ "first explicit prompt", "second explicit prompt" }, [_][]const u8{ "first mock reply", "second mock reply" }, 1..) |submit_empty, prompt_text, reply_text, index| {
        var capture: LiteralBlankCustomWitness = .{ .owner = &live, .submit_empty = submit_empty };
        var result = live.promptInputWithDeferredCustomMessage(.{ .text = prompt_text }, .{ .context = &capture, .receive = LiteralBlankCustomWitness.local });
        defer result.deinit(a);
        try t.expect(result.prompt == .completed and result.custom == .committed);
        try t.expectEqualStrings(reply_text, result.prompt.completed.final_text);
        try t.expect(capture.staged and capture.attempted == 1);
        try t.expectEqualStrings("zzzz", &capture.editor);
        try t.expectEqual(index, mock.index);
        try t.expect(!live.state().running and live.pending() == 0);
    }

    var reopened = try createAgentSession(a, t.io, options);
    defer reopened.deinit();
    var recorded = try reopened.getMessages(a);
    defer recorded.deinit();
    try t.expectEqual(@as(usize, 8), recorded.entries.len);
    const Case = struct { ordinal: usize, kind: []const u8, text: []const u8, display: bool };
    const expected = [_]Case{
        .{ .ordinal = 0, .kind = "idle-empty", .text = "", .display = false },
        .{ .ordinal = 1, .kind = "idle-space", .text = " \t\r\n", .display = true },
        .{ .ordinal = 4, .kind = "deferred-empty", .text = "", .display = true },
        .{ .ordinal = 7, .kind = "deferred-space", .text = "\t \r\n", .display = false },
    };
    for (expected) |want| {
        const row = recorded.entries[want.ordinal];
        try t.expectEqualStrings("custom", row.role);
        try t.expectEqualStrings(want.kind, row.custom_type.?);
        try t.expectEqualStrings(want.text, row.content);
        try t.expectEqual(want.display, row.display.?);
        if (want.ordinal == 0) {
            try t.expect(row.parent_id == null);
        } else {
            try t.expectEqualStrings(recorded.entries[want.ordinal - 1].id, row.parent_id.?);
        }
    }
    try t.expectEqualStrings("assistant", recorded.entries[3].role);
    try t.expectEqualStrings("assistant", recorded.entries[6].role);
    try t.expectEqual(@as(usize, 2), mock.index);
}

test "SDK deferred custom message stays out of the tool pair and waits for prompt settlement" {
    const t = std.testing;
    const a = t.allocator;
    const Witness = struct {
        owner: *AgentSession = undefined,
        phase: enum { before_tool, staged, read_admitted, result, done, old_outcome } = .before_tool,
        rejected_scopes: usize = 0,
        clean: bool = true,

        fn checkOutside(self: *@This()) void {
            t.expectError(error.DeferredCustomNotInLocalListener, self.owner.stageCustomMessageAfterRun(.{
                .custom_type = "outside",
                .content = "must not append",
                .display = true,
            })) catch {
                self.clean = false;
                return;
            };
            self.rejected_scopes += 1;
        }

        fn onRegistered(raw: ?*anyopaque, value: Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (value.kind == .tool_call or value.kind == .tool_result) self.checkOutside();
        }

        fn onRead(raw: ?*anyopaque) ReadPolicyDecision {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.checkOutside();
            if (self.phase != .staged or self.owner.store.session.entries.items.len != 2) self.clean = false;
            self.phase = .read_admitted;
            return .permit;
        }

        fn lifecycle(_: ?*anyopaque, _: NativeLifecycleEvent) void {}

        fn onForkReview(raw: ?*anyopaque, operation: NativeSessionOperation) NativeSessionDecision {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.checkOutside();
            if (operation != .fork or self.phase != .old_outcome) self.clean = false;
            return .refuse;
        }

        fn onOutcome(raw: ?*anyopaque, value: NativePromptOutcome) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.checkOutside();
            if (value != .succeeded or self.phase != .done or self.owner.store.session.entries.items.len != 4)
                self.clean = false;
            self.phase = .old_outcome;
        }

        fn local(raw: ?*anyopaque, value: Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const owner = self.owner;
            switch (value.kind) {
                .tool_call => {
                    if (self.phase != .before_tool or owner.store.session.entries.items.len != 2) self.clean = false;
                    var kind = "literal:fixture".*;
                    var bytes = "/not-an-action deferred fixture".*;
                    const message = CustomMessage{ .custom_type = &kind, .content = &bytes, .display = false };
                    t.expectError(error.AgentBusy, owner.sendCustomMessage(message)) catch {
                        self.clean = false;
                    };
                    t.expectError(error.AgentBusy, owner.newSession()) catch {
                        self.clean = false;
                    };
                    var nested = owner.promptInputWithOutcome(.{ .text = "must not reenter" }, null);
                    defer nested.deinit(owner.gpa);
                    if (nested != .not_started or nested.not_started != error.AgentBusy) self.clean = false;
                    const admitted = owner.stageCustomMessageAfterRun(message) catch {
                        self.clean = false;
                        return;
                    };
                    if (admitted != .staged or owner.pending() != 0 or owner.store.session.entries.items.len != 2)
                        self.clean = false;
                    @memset(&kind, '!');
                    @memset(&bytes, '!');
                    self.phase = .staged;
                },
                .tool_result => {
                    if (self.phase != .read_admitted or value.is_error or
                        !std.mem.eql(u8, value.text, "owned synthetic text") or
                        owner.store.session.entries.items.len != 3)
                        self.clean = false;
                    self.phase = .result;
                },
                .done => {
                    if (self.phase != .result or owner.store.session.entries.items.len != 4 or owner.abort())
                        self.clean = false;
                    t.expectError(error.TurnAlreadyFinished, owner.followUp("ordinary admission is closed")) catch {
                        self.clean = false;
                    };
                    self.phase = .done;
                },
                else => {},
            }
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "custom-fixture.txt", .data = "owned synthetic text" });
    var path_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = path_buffer[0..try tmp.dir.realPath(t.io, &path_buffer)];
    var mock = try ai.mock.MockModel.loadFromJson(a,
        \\[
        \\ {"expect":{"tools":["read"]},"tool_calls":[{"id":"owned-pair","name":"read","arguments":{"path":"custom-fixture.txt"}}]},
        \\ {"content":"settled answer","expect":{"roles":["system","user","assistant","tool"],"last_tool_call_id":"owned-pair","last_contains":"owned synthetic text","last_is_error":false}},
        \\ {"content":"explicit next answer","expect":{"roles":["system","user","assistant","tool","assistant","user","user"],"last_contains":"explicit host request"}}
        \\]
    );
    defer mock.deinit(a);
    var witness: Witness = .{};
    var owner = try createAgentSession(a, t.io, .{
        .client = mock.client(),
        .id = "deferred-custom-fixture",
        .cwd = dir,
        .directory = dir,
        .tools = &.{.read},
        .read_policy = .{ .context = &witness, .decide = Witness.onRead },
        .native_extension = .{
            .id = "deferred.custom",
            .manifest = "{\"id\":\"deferred.custom\",\"version\":2,\"capabilities\":[\"lifecycle\",\"prompt-outcomes\",\"session-preflight\"]}",
            .context = &witness,
            .receive = Witness.lifecycle,
            .observe_prompt = Witness.onOutcome,
            .before_session_transition = Witness.onForkReview,
        },
    });
    defer owner.deinit();
    witness.owner = &owner;
    _ = try owner.subscribe(.{ .context = &witness, .receive = Witness.onRegistered });
    const outside: CustomMessage = .{ .custom_type = "outside", .content = "no", .display = true };
    try t.expectError(error.DeferredCustomNotInLocalListener, owner.stageCustomMessageAfterRun(outside));
    const opening = try owner.checkpointActiveHistory();
    var cold = owner.promptInputWithDeferredCustomMessage(.{ .text = " " }, .{ .context = &witness, .receive = Witness.local });
    defer cold.deinit(a);
    try t.expect(cold.prompt == .not_started and cold.prompt.not_started == error.EmptyPrompt and cold.custom == .not_staged);
    try t.expect(owner.deferred_custom_delivery == null and mock.index == 0);
    var answer = owner.promptInputWithDeferredCustomMessage(.{ .text = "run the owned read fixture" }, .{ .context = &witness, .receive = Witness.local });
    defer answer.deinit(a);
    try t.expectEqual(.completed, std.meta.activeTag(answer.prompt));
    try t.expectEqualStrings("settled answer", answer.prompt.completed.final_text);
    try t.expectEqual(.committed, std.meta.activeTag(answer.custom));
    try t.expectEqual(@as(usize, 2), mock.index);
    try t.expect(witness.clean and witness.phase == .old_outcome and !owner.running and !owner.queue.busy());
    try t.expectEqual(@as(usize, 4), witness.rejected_scopes);
    try t.expect(!owner.state().compacting and owner.pending() == 0);
    try t.expectError(error.DeferredCustomNotInLocalListener, owner.stageCustomMessageAfterRun(outside));
    try t.expectError(error.NativeSessionTransitionRefused, owner.forkBefore(a, "m1"));
    try t.expect(witness.clean);
    try t.expectEqual(@as(usize, 5), witness.rejected_scopes);
    var delivered = try owner.getActiveEntriesSinceCheckpoint(a, opening);
    defer delivered.deinit();
    try t.expectEqual(@as(usize, 5), delivered.entries.len);

    var reopened = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "deferred-custom-fixture", .cwd = dir, .directory = dir });
    defer reopened.deinit();
    var history = try reopened.getMessages(a);
    defer history.deinit();
    try t.expectEqual(@as(usize, 5), history.entries.len);
    try t.expectEqualStrings("assistant", history.entries[1].role);
    try t.expect(history.entries[1].tool_calls_json != null);
    try t.expectEqualStrings(history.entries[1].id, history.entries[2].parent_id.?);
    try t.expectEqualStrings("tool", history.entries[2].role);
    try t.expectEqualStrings("owned-pair", history.entries[2].tool_call_id.?);
    try t.expectEqualStrings("settled answer", history.entries[3].content);
    const custom = history.entries[4];
    try t.expectEqualStrings(history.entries[3].id, custom.parent_id.?);
    try t.expectEqualStrings("custom", custom.role);
    try t.expectEqualStrings("literal:fixture", custom.custom_type.?);
    try t.expectEqualStrings("/not-an-action deferred fixture", custom.content);
    try t.expect(!custom.display.? and custom.timestamp_ms != null);
    var display = try reopened.transcript(a);
    defer display.deinit();
    try t.expect(display.rows[4].text == null);
    var next = try reopened.prompt("explicit host request", null);
    defer next.deinit(a);
    try t.expectEqualStrings("explicit next answer", next.final_text);
    try t.expectEqual(@as(usize, 3), mock.index);
}

test "SDK deferred custom staging and append failures preserve the old prompt disposition" {
    const t = std.testing;
    const a = t.allocator;
    const Fault = enum { bad_type, oversized, duplicate, stage_oom, abort_early, abort_at_assistant, exhausted_turn, run_failed, pending_limit, append_oom };
    const Witness = struct {
        owner: *AgentSession,
        failures: *t.FailingAllocator,
        fault: Fault,
        acted: bool = false,
        clean: bool = true,
        action_ok: bool = false,

        const message: CustomMessage = .{ .custom_type = "literal", .content = "must not survive these fixtures", .display = true };

        fn local(raw: ?*anyopaque, value: Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (value.kind == .user and !self.acted) {
                self.acted = true;
                self.onInput();
            }
            if (value.kind == .assistant) switch (self.fault) {
                .abort_at_assistant => self.action_ok = self.owner.abort(),
                .pending_limit => {
                    self.owner.followUp("owned pending at limit") catch {
                        self.clean = false;
                        return;
                    };
                    self.action_ok = true;
                },
                else => {},
            };
            if (value.kind == .done and self.fault == .append_oom) {
                // Nonpersistent old run: its final save needs no allocation.
                self.failures.fail_index = self.failures.alloc_index;
                self.action_ok = true;
            }
        }

        fn onInput(self: *@This()) void {
            const owner = self.owner;
            switch (self.fault) {
                .bad_type => {
                    t.expectError(error.InvalidCustomType, owner.stageCustomMessageAfterRun(.{
                        .custom_type = "bad\x1b",
                        .content = message.content,
                        .display = message.display,
                    })) catch {
                        self.clean = false;
                    };
                    return self.closed();
                },
                .oversized => {
                    t.expectError(error.CustomMessageTooLarge, owner.stageCustomMessageAfterRun(.{
                        .custom_type = message.custom_type,
                        .content = "x" ** 65537,
                        .display = message.display,
                    })) catch {
                        self.clean = false;
                    };
                    return self.closed();
                },
                .stage_oom => {
                    const previous = self.failures.fail_index;
                    // Count the copied label, then fail the content allocation.
                    self.failures.fail_index = self.failures.alloc_index + 1;
                    defer self.failures.fail_index = previous;
                    t.expectError(error.OutOfMemory, owner.stageCustomMessageAfterRun(message)) catch {
                        self.clean = false;
                    };
                    return self.closed();
                },
                else => {},
            }
            const stage = owner.stageCustomMessageAfterRun(message) catch {
                self.clean = false;
                return;
            };
            if (stage != .staged) self.clean = false;
            switch (self.fault) {
                .duplicate => {
                    t.expectError(error.DeferredCustomAlreadyStaged, owner.stageCustomMessageAfterRun(message)) catch {
                        self.clean = false;
                    };
                    self.closed();
                },
                .abort_early => self.action_ok = owner.abort(),
                else => {},
            }
        }

        fn closed(self: *@This()) void {
            t.expectError(error.DeferredCustomAdmissionClosed, self.owner.stageCustomMessageAfterRun(message)) catch {
                self.clean = false;
            };
        }
    };
    const completed = "[{\"content\":\"old answer\",\"expect\":{\"tools\":[]}}]";
    const cases = [_]struct {
        fault: Fault,
        fixture: []const u8 = completed,
        prompt: std.meta.Tag(PromptCompletion) = .completed,
        settlement: std.meta.Tag(DeferredCustomSettlement) = .stage_refused,
        reason: ?anyerror = null,
        records: usize = 2,
        consumed: usize = 1,
    }{
        .{ .fault = .bad_type, .reason = error.InvalidCustomType },
        .{ .fault = .oversized, .reason = error.CustomMessageTooLarge },
        .{ .fault = .duplicate, .reason = error.DeferredCustomAlreadyStaged },
        .{ .fault = .stage_oom, .reason = error.OutOfMemory },
        .{ .fault = .abort_early, .prompt = .aborted, .settlement = .discarded, .records = 0, .consumed = 0 },
        .{ .fault = .abort_at_assistant, .prompt = .aborted, .settlement = .discarded },
        .{
            .fault = .exhausted_turn,
            .fixture = "[{\"tool_calls\":[{\"id\":\"blocked\",\"name\":\"read\",\"arguments\":{\"path\":\"not-opened\"}}]}]",
            .prompt = .turn_limit,
            .settlement = .discarded,
            .records = 3,
        },
        .{ .fault = .run_failed, .fixture = "[{\"failure\":\"unavailable\"}]", .prompt = .run_failed, .settlement = .discarded, .records = 0 },
        .{ .fault = .pending_limit, .prompt = .turn_limit, .settlement = .discarded },
        .{
            .fault = .append_oom,
            .fixture = "[{\"content\":\"old answer\"},{\"content\":\"clean next answer\",\"expect\":{\"roles\":[\"system\",\"user\",\"assistant\",\"user\"]}}]",
            .settlement = .append_refused,
            .reason = error.OutOfMemory,
        },
    };
    for (cases) |case| {
        var mock = try ai.mock.MockModel.loadFromJson(a, case.fixture);
        defer mock.deinit(a);
        var failures = t.FailingAllocator.init(a, .{});
        var owner = try createAgentSession(failures.allocator(), t.io, .{
            .client = mock.client(),
            .id = "deferred-custom-fault",
            .max_turns = if (case.fault == .exhausted_turn or case.fault == .pending_limit) 1 else 16,
        });
        defer owner.deinit();
        const old_fail = failures.fail_index;
        var witness: Witness = .{ .owner = &owner, .failures = &failures, .fault = case.fault };
        var answer = owner.promptInputWithDeferredCustomMessage(.{ .text = "fictional guarded turn" }, .{ .context = &witness, .receive = Witness.local });
        defer answer.deinit(owner.gpa);
        failures.fail_index = old_fail;
        try t.expect(witness.clean and witness.acted);
        try t.expectEqual(case.prompt, std.meta.activeTag(answer.prompt));
        try t.expectEqual(case.settlement, std.meta.activeTag(answer.custom));
        switch (answer.prompt) {
            .completed => |result| try t.expectEqualStrings("old answer", result.final_text),
            .run_failed => |err| try t.expect(err == error.ProviderUnavailable),
            .turn_limit => |result| try t.expect(result.hit_turn_limit),
            else => {},
        }
        switch (answer.custom) {
            .stage_refused, .append_refused => |err| try t.expect(err == case.reason.?),
            .discarded => |reason| {
                const expected: @TypeOf(reason) = switch (case.fault) {
                    .abort_early, .abort_at_assistant => .aborted,
                    .exhausted_turn, .pending_limit => .turn_limit,
                    .run_failed => .run_failed,
                    else => return error.UnexpectedDiscard,
                };
                try t.expectEqual(expected, reason);
            },
            else => return error.UnexpectedDeferredCustomSettlement,
        }
        switch (case.fault) {
            .abort_early, .abort_at_assistant, .pending_limit, .append_oom => try t.expect(witness.action_ok),
            else => {},
        }
        try t.expectEqual(case.fault == .stage_oom or case.fault == .append_oom, failures.has_induced_failure);
        try t.expectEqual(@as(usize, @intFromBool(case.fault == .pending_limit)), owner.pending());
        if (case.fault == .pending_limit) {
            var queued = try owner.getQueue(a);
            defer queued.deinit();
            try t.expectEqual(@as(usize, 1), queued.follow_up.len);
            try t.expectEqualStrings("owned pending at limit", queued.follow_up[0]);
        }
        try t.expectEqual(case.consumed, mock.index);
        try t.expectEqual(case.records, try owner.getEntryCount());
        for (owner.store.session.entries.items) |entry| try t.expect(!std.mem.eql(u8, entry.role, "custom"));
        try t.expect(owner.deferred_custom_delivery == null and !owner.running and !owner.queue.busy() and owner.store.path == null);
        try t.expectError(error.DeferredCustomNotInLocalListener, owner.stageCustomMessageAfterRun(Witness.message));
        if (case.fault == .append_oom) {
            var next = try owner.prompt("explicit recovery request", null);
            defer next.deinit(owner.gpa);
            try t.expectEqualStrings("clean next answer", next.final_text);
            try t.expectEqual(@as(usize, 2), mock.index);
            try t.expectEqual(@as(usize, 4), try owner.getEntryCount());
        }
    }
}

test "SDK explicit deferred custom FIFO commits owned ordered pairs atomically and keeps old prompt outcomes" {
    const t = std.testing;
    const a = t.allocator;
    const row_types = [_][]const u8{ "one", "two", "three", "four", "five", "six", "seven", "eight" };
    const row_texts = [_][]const u8{ "literal", "", " \t", "four", "five", "six", "seven", "z" ** (64 * 1024 - 25) };
    const FifoCase = enum { success, count_refused, bytes_refused, invalid, admission_oom, append_oom, save_refused, cancel, limit, no_stage };
    const FifoWitness = struct {
        owner: *AgentSession = undefined,
        mock: *ai.mock.MockModel,
        failures: *t.FailingAllocator,
        directory: []const u8,
        mode: FifoCase,
        clean: bool = true,
        pairs: usize = 0,
        ordinary_done: usize = 0,
        registered_events: usize = 0,
        local_events: usize = 0,
        last_registered: ?agent.EventKind = null,
        outcomes: usize = 0,
        nested_observations: usize = 0,
        winner: bool = false,
        restored: bool = false,
        cancel_accepted: bool = false,

        const simple: CustomMessage = .{ .custom_type = "staged", .content = "fictional deferred row", .display = false };

        fn stage(self: *@This(), message: CustomMessage) bool {
            const admitted = self.owner.stageCustomMessageAfterRun(message) catch {
                self.clean = false;
                return false;
            };
            if (admitted != .staged) self.clean = false;
            return admitted == .staged;
        }

        fn refuse(self: *@This(), message: CustomMessage, expected: anyerror) void {
            t.expectError(expected, self.owner.stageCustomMessageAfterRun(message)) catch {
                self.clean = false;
            };
            t.expectError(error.DeferredCustomAdmissionClosed, self.owner.stageCustomMessageAfterRun(simple)) catch {
                self.clean = false;
            };
        }

        fn registeredEvent(raw: ?*anyopaque, event: Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.registered_events != self.local_events or self.owner.reading_archive) self.clean = false;
            self.registered_events += 1;
            self.last_registered = event.kind;
        }

        fn localEvent(raw: ?*anyopaque, event: Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.registered_events != self.local_events + 1 or self.last_registered != @as(?agent.EventKind, event.kind)) self.clean = false;
            self.local_events += 1;
            if (event.kind == .user) switch (self.mode) {
                .success => {
                    var label = "one".*;
                    var editor = "literal".*;
                    if (!self.stage(.{ .custom_type = &label, .content = &editor, .display = true })) return;
                    @memset(&label, '!');
                    @memset(&editor, '!');
                    for (1..row_types.len) |index| {
                        if (!self.stage(.{ .custom_type = row_types[index], .content = row_texts[index], .display = index % 2 == 0 })) return;
                    }
                },
                .count_refused => {
                    for (0..8) |_| if (!self.stage(simple)) return;
                    self.refuse(simple, error.TooManyDeferredCustomMessages);
                },
                .bytes_refused => {
                    if (!self.stage(.{ .custom_type = "exact", .content = "x" ** (64 * 1024), .display = true })) return;
                    self.refuse(.{ .custom_type = "excess", .content = "x", .display = false }, error.DeferredCustomBatchTooLarge);
                },
                .invalid => {
                    if (!self.stage(simple)) return;
                    self.refuse(.{ .custom_type = "bad", .content = "x\x00", .display = false }, error.BinaryInputNotSupported);
                },
                .admission_oom => {
                    if (!self.stage(simple)) return;
                    const previous = self.failures.fail_index;
                    self.failures.fail_index = self.failures.alloc_index;
                    defer self.failures.fail_index = previous;
                    self.refuse(simple, error.OutOfMemory);
                },
                .append_oom, .save_refused, .cancel, .limit => {
                    if (!self.stage(simple) or !self.stage(.{ .custom_type = "second", .content = "secondary owned row", .display = true })) return;
                    if (self.mode == .cancel) self.cancel_accepted = self.owner.abort();
                },
                .no_stage => {},
            };
            if (event.kind == .assistant and self.mode == .limit) {
                self.owner.followUp("retained fictional draft") catch {
                    self.clean = false;
                    return;
                };
                self.restored = self.stage(.{ .custom_type = "third", .content = "after nested observer", .display = false });
            }
            if (event.kind == .done) {
                self.ordinary_done += 1;
                if (self.mode == .append_oom) self.failures.fail_index = self.failures.alloc_index;
            }
        }

        fn pending(raw: ?*anyopaque, text: PendingQueueText) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (text.follow_up.len == 0) return;
            self.nested_observations += 1;
            if (self.owner.deferred_custom_delivery != null) self.clean = false;
            t.expectError(error.DeferredCustomNotInLocalListener, self.owner.stageCustomMessageAfterRun(simple)) catch {
                self.clean = false;
            };
        }

        fn lifecycle(_: ?*anyopaque, _: NativeLifecycleEvent) void {}

        fn outcome(raw: ?*anyopaque, value: NativePromptOutcome) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.outcomes += 1;
            if (self.pairs != 0 or self.owner.deferred_custom_delivery != null) self.clean = false;
            if (self.mode != .save_refused or value != .succeeded) return;
            // An independent fictional owner reopens the ordinary prompt
            // after its successful save, then makes its own inert commit.
            var other = createAgentSession(a, t.io, .{
                .client = self.mock.client(),
                .id = "fifo-custom-fixture",
                .cwd = self.directory,
                .directory = self.directory,
            }) catch {
                self.clean = false;
                return;
            };
            defer other.deinit();
            other.sendCustomMessage(.{ .custom_type = "winner", .content = "independently saved fictional row", .display = true }) catch {
                self.clean = false;
                return;
            };
            self.winner = true;
        }

        fn savedExact(owner: *const AgentSession) !bool {
            const raw = try Io.Dir.cwd().readFileAlloc(t.io, owner.store.path.?, a, .limited(256 * 1024));
            defer a.free(raw);
            const expected = try owner.store.session.toJsonl(a);
            defer a.free(expected);
            return std.mem.eql(u8, raw, expected);
        }

        fn committed(raw: ?*anyopaque, event: CustomCommitEvent) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const owner = self.owner;
            const index = self.pairs / 2;
            if (self.mode != .success or index >= row_types.len or owner.store.session.entries.items.len != row_types.len + 2) {
                self.clean = false;
                return;
            }
            const kind: @FieldType(CustomCommitEvent, "kind") = if (self.pairs % 2 == 0) .message_start else .message_end;
            const row = &owner.store.session.entries.items[index + 2];
            if (event.kind != kind or event.entry_id.ptr != row.id.ptr or event.message.content.ptr != row.content.ptr or
                !std.mem.eql(u8, event.message.custom_type, row_types[index]) or
                !std.mem.eql(u8, event.message.content, row_texts[index]) or event.message.display != (index % 2 == 0) or
                !std.mem.eql(u8, row.parent_id.?, owner.store.session.entries.items[index + 1].id) or
                !owner.running or !owner.reading_archive or owner.store.session.dirty or owner.abort() or
                self.outcomes != 1 or self.ordinary_done != 1)
                self.clean = false;
            const exact = savedExact(owner) catch false;
            if (!exact) self.clean = false;
            t.expectError(error.AgentBusy, owner.sendCustomMessage(simple)) catch {
                self.clean = false;
            };
            t.expectError(error.TurnAlreadyFinished, owner.followUp("closed draft")) catch {
                self.clean = false;
            };
            t.expectError(error.DeferredCustomNotInLocalListener, owner.stageCustomMessageAfterRun(simple)) catch {
                self.clean = false;
            };
            self.pairs += 1;
        }
    };

    for ([_]FifoCase{ .success, .count_refused, .bytes_refused, .invalid, .admission_oom, .append_oom, .save_refused, .cancel, .limit, .no_stage }) |mode| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var path_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
        const directory = path_buffer[0..try tmp.dir.realPath(t.io, &path_buffer)];
        var mock = try ai.mock.MockModel.loadFromJson(a, "[{\"content\":\"fictional answer\",\"expect\":{\"tools\":[]}}]");
        defer mock.deinit(a);
        var failures = t.FailingAllocator.init(a, .{});
        var witness: FifoWitness = .{ .mode = mode, .mock = &mock, .failures = &failures, .directory = directory };
        var owner = try createAgentSession(failures.allocator(), t.io, .{
            .client = mock.client(),
            .id = "fifo-custom-fixture",
            .cwd = directory,
            .directory = if (mode == .success or mode == .save_refused) directory else null,
            .max_turns = if (mode == .limit) 1 else 16,
            .stream = false,
            .native_extension = .{
                .id = "fifo.fixture",
                .manifest = "{\"id\":\"fifo.fixture\",\"version\":1,\"capability\":\"lifecycle-prompt-outcomes\"}",
                .context = &witness,
                .receive = FifoWitness.lifecycle,
                .observe_prompt = FifoWitness.outcome,
            },
        });
        defer owner.deinit();
        witness.owner = &owner;
        if (mode == .limit) try owner.subscribePendingQueue(.{ .context = &witness, .receive = FifoWitness.pending });
        const token = try owner.subscribe(.{ .context = &witness, .receive = FifoWitness.registeredEvent });
        const local: Listener = .{ .context = &witness, .receive = FifoWitness.localEvent };
        const commits: CustomCommitListener = .{ .context = &witness, .receive = FifoWitness.committed };
        var invalid_input = owner.promptInputWithDeferredCustomMessages(.{ .text = " " }, local, commits);
        defer invalid_input.deinit(owner.gpa);
        try t.expect(invalid_input.prompt == .not_started and invalid_input.prompt.not_started == error.EmptyPrompt);
        try t.expect(invalid_input.custom == .not_staged and witness.pairs == 0 and mock.index == 0);
        try t.expectError(error.DeferredCustomNotInLocalListener, owner.stageCustomMessageAfterRun(FifoWitness.simple));

        const old_fail = failures.fail_index;
        var result = owner.promptInputWithDeferredCustomMessages(.{ .text = "fictional FIFO request" }, local, commits);
        defer result.deinit(owner.gpa);
        failures.fail_index = old_fail;
        try t.expect(witness.clean and witness.outcomes == 1 and witness.registered_events == witness.local_events);
        try t.expect(owner.unsubscribe(token));
        try t.expect(!owner.running and !owner.reading_archive and owner.deferred_custom_delivery == null);
        try t.expectEqual(@as(usize, @intFromBool(mode != .cancel)), mock.index);
        try t.expectEqual(mode == .admission_oom or mode == .append_oom, failures.has_induced_failure);
        try t.expectError(error.DeferredCustomNotInLocalListener, owner.stageCustomMessageAfterRun(FifoWitness.simple));
        if (mode == .cancel) {
            try t.expect(result.prompt == .aborted and witness.cancel_accepted);
            try t.expect(result.custom == .discarded and result.custom.discarded == .aborted);
        } else if (mode == .limit) {
            try t.expect(result.prompt == .turn_limit and result.prompt.turn_limit.hit_turn_limit);
            try t.expect(result.custom == .discarded and result.custom.discarded == .turn_limit);
            try t.expect(witness.nested_observations == 1 and witness.restored and owner.pending() == 1);
            try owner.clearQueue();
        } else {
            try t.expect(result.prompt == .completed);
            try t.expectEqualStrings("fictional answer", result.prompt.completed.final_text);
        }
        switch (mode) {
            .success => {
                try t.expect(result.custom == .committed and witness.pairs == 16);
                try t.expectEqual(@as(usize, 10), try owner.getEntryCount());
                try t.expectEqual(@as(u64, 11), owner.store.session.next_seq);
                try t.expect(try FifoWitness.savedExact(&owner));
            },
            .count_refused, .bytes_refused, .invalid, .admission_oom => {
                const expected: anyerror = switch (mode) {
                    .count_refused => error.TooManyDeferredCustomMessages,
                    .bytes_refused => error.DeferredCustomBatchTooLarge,
                    .invalid => error.BinaryInputNotSupported,
                    .admission_oom => error.OutOfMemory,
                    else => unreachable,
                };
                try t.expect(result.custom == .stage_refused and result.custom.stage_refused == expected);
            },
            .append_oom => try t.expect(result.custom == .append_refused and result.custom.append_refused == error.OutOfMemory),
            .save_refused => {
                try t.expect(witness.winner and result.custom == .append_refused and result.custom.append_refused == error.SessionChanged);
                var reopened = try createAgentSession(a, t.io, .{ .client = mock.client(), .cwd = directory, .directory = directory, .id = "fifo-custom-fixture" });
                defer reopened.deinit();
                try t.expectEqual(@as(usize, 3), try reopened.getEntryCount());
                try t.expect(!owner.store.session.dirty and owner.store.session.next_seq == 3);
                try t.expectEqual(@as(u64, 4), reopened.store.session.next_seq);
                try t.expectEqualStrings("independently saved fictional row", reopened.store.session.entries.items[2].content);
                try t.expect(try FifoWitness.savedExact(&reopened));
            },
            .no_stage => try t.expect(result.custom == .not_staged),
            .cancel, .limit => {},
        }
        if (mode != .success) {
            try t.expectEqual(@as(usize, 0), witness.pairs);
            try t.expectEqual(@as(usize, if (mode == .cancel) 0 else 2), try owner.getEntryCount());
            if (mode != .cancel) try t.expectEqual(@as(u64, 3), owner.store.session.next_seq);
            for (owner.store.session.entries.items) |entry| try t.expect(!std.mem.eql(u8, entry.role, "custom"));
        }
        try t.expectEqual(@as(usize, @intFromBool(mode != .cancel and mode != .limit)), witness.ordinary_done);
    }

    const NoCommitWitness = struct {
        count: usize = 0,
        fn receive(raw: ?*anyopaque, _: CustomCommitEvent) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.count += 1;
        }
    };
    var guard_mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer guard_mock.deinit(a);
    var first = try createAgentSession(a, t.io, .{ .client = guard_mock.client(), .id = "same-fifo-id" });
    defer first.deinit();
    var foreign = try createAgentSession(a, t.io, .{ .client = guard_mock.client(), .id = "same-fifo-id" });
    defer foreign.deinit();
    var guard_fifo: DeferredCustomFifo = .{};
    defer guard_fifo.clear(a);
    var guard_slot: DeferredCustomStage = .{ .gpa = a, .fifo = &guard_fifo };
    defer guard_slot.clear();
    _ = try guard_fifo.admit(&guard_slot, &first, FifoWitness.simple);
    _ = try guard_fifo.admit(&guard_slot, &first, .{ .custom_type = "second", .content = "other owned row", .display = true });
    var untouched: NoCommitWitness = .{};
    const guard_commits: CustomCommitListener = .{ .context = &untouched, .receive = NoCommitWitness.receive };
    const redirected = foreign.settleDeferredCustomFifo(&guard_slot, &guard_fifo, .completed, guard_commits);
    try t.expect(redirected == .discarded and redirected.discarded == .owner_changed);
    try first.newSession();
    const replaced = first.settleDeferredCustomFifo(&guard_slot, &guard_fifo, .completed, guard_commits);
    try t.expect(replaced == .discarded and replaced.discarded == .owner_changed);
    try t.expect(untouched.count == 0 and guard_mock.index == 0);
    try t.expectEqual(@as(usize, 0), try first.getEntryCount());
    try t.expectEqual(@as(usize, 0), try foreign.getEntryCount());
}

test "SDK deferred custom settlement rejects a different or replaced owner without rerouting" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var owner = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "same-fictional-id" });
    defer owner.deinit();
    var other = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "same-fictional-id" });
    defer other.deinit();
    var bound: DeferredCustomStage = .{ .gpa = a };
    defer bound.clear();
    // A private owner fence control only; the public slot cannot outlive
    // its synchronous prompt or be given to another owning facade.
    _ = try bound.admit(&owner, .{ .custom_type = "owned", .content = "must not reroute", .display = true });
    const foreign = other.settleDeferredCustom(&bound, .completed);
    try t.expect(foreign == .discarded and foreign.discarded == .owner_changed);
    try owner.newSession();
    const replaced = owner.settleDeferredCustom(&bound, .completed);
    try t.expect(replaced == .discarded and replaced.discarded == .owner_changed);
    try t.expectEqual(@as(usize, 0), try owner.getEntryCount());
    try t.expectEqual(@as(usize, 0), try other.getEntryCount());

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = path_buffer[0..try tmp.dir.realPath(t.io, &path_buffer)];
    var saved = try createAgentSession(a, t.io, .{ .client = mock.client(), .cwd = dir, .directory = dir, .id = "same-saved-id" });
    defer saved.deinit();
    try saved.sendCustomMessage(.{ .custom_type = "control", .content = "old settled row", .display = true });
    var saved_binding: DeferredCustomStage = .{ .gpa = a };
    defer saved_binding.clear();
    _ = try saved_binding.admit(&saved, .{ .custom_type = "owned", .content = "must not cross a reopen", .display = true });
    try t.expect(saved_binding.stamp == null and saved.history_selection_stamp == null);
    try saved.switchSession("same-saved-id");
    try t.expect(saved.history_selection_stamp == null);
    const reopened = saved.settleDeferredCustom(&saved_binding, .completed);
    try t.expect(reopened == .discarded and reopened.discarded == .owner_changed);
    try t.expectEqual(@as(usize, 1), try saved.getEntryCount());
    try t.expectEqualStrings("old settled row", saved.store.session.entries.items[0].content);
    try t.expectEqual(@as(usize, 0), mock.index);
}

test "typed history outlives compact, fork, clone and session replacement without provider secrets" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var mock = try ai.mock.MockModel.loadFromJson(a,
        \\[{"content":"first answer"},{"content":"second answer"},
        \\ {"content":"fork answer","expect":{"roles":["system","user","assistant","user"],"last_contains":"edited"}}]
    );
    defer mock.deinit(a);
    const original = "literal.jsonl";
    var before: History = undefined;
    {
        var session = try createAgentSession(a, io, .{ .client = mock.client(), .id = original, .directory = dir, .model = "testing" });
        defer session.deinit();
        try std.testing.expectError(error.InvalidSessionName, session.setSessionName("unsafe\x1b"));
        try session.setSessionName("\u{2009}Title λ \u{feff}\n");
        for ([_][]const u8{ "first", "/help @not-a-command" }) |text| {
            var result = try session.prompt(text, null);
            defer result.deinit(a);
        }
        try session.label("m3", "draft");
        session.store.session.entries.items[1].continuation = try a.dupe(u8, "private provider state");
        before = try session.getMessages(a);
        errdefer before.deinit();
        try std.testing.expect(!@hasField(History.Entry, "continuation"));
        try std.testing.expectError(error.NotUserMessage, session.forkBefore(a, "m2"));
        try std.testing.expectError(error.UnknownEntry, session.forkBefore(a, "missing"));
        const draft = try session.forkBefore(a, "m3");
        defer a.free(draft);
        try std.testing.expectEqualStrings("/help @not-a-command", draft);
        try std.testing.expectEqual(2, (try session.stats()).totalMessages);
        const fork_id = try a.dupe(u8, (try session.stats()).sessionId);
        defer a.free(fork_id);
        const changed = try std.mem.concat(a, u8, &.{ draft, " edited" });
        defer a.free(changed);
        var changed_result = try session.prompt(changed, null);
        defer changed_result.deinit(a);
        try std.testing.expectEqualStrings("fork answer", changed_result.final_text);

        try std.testing.expectError(error.InvalidSessionId, session.switchSession("../escape"));
        try std.testing.expectError(error.SelectedSessionNotFound, session.switchSession("literal"));
        try std.testing.expectEqualStrings(fork_id, (try session.stats()).sessionId);
        try session.switchSession(original);
        const condensed = (try session.compact(.{ .keep_recent = 2 })).?;
        try std.testing.expectEqual(3, condensed.activeMessages);
        try std.testing.expect(condensed.tokensBefore > 0);
        try std.testing.expect(condensed.estimatedTokensAfter.? > 0);
        var active = try session.getMessages(a);
        defer active.deinit();
        try std.testing.expectEqual(.summary, active.entries[0].kind);
        try std.testing.expectEqual(.replay, active.entries[1].kind);
        try std.testing.expectEqualStrings("second answer", active.entries[2].content);
        try std.testing.expectError(error.NotUserMessage, session.forkBefore(a, active.entries[0].id));
        try session.cloneSession();
        try std.testing.expect(!std.mem.eql(u8, original, (try session.stats()).sessionId));
        var tree = try session.getEntries(a);
        defer tree.deinit();
        try std.testing.expectEqual(7, tree.entries.len);
        try session.selectLeaf("m2");
        var graph = try session.getTree(a);
        defer graph.deinit();
        try std.testing.expectEqual(7, graph.entries.len);
        for (graph.entries, tree.entries) |node, entry| {
            try std.testing.expectEqualStrings(entry.id, node.entryId);
            try std.testing.expectEqual(std.mem.eql(u8, "m2", entry.id), node.active);
            try std.testing.expectEqual(std.mem.eql(u8, "m1", entry.id) or node.active, node.onActivePath);
        }
        try std.testing.expectEqual(2, (try session.stats()).activeContextEntries);
        try session.newSession();
        try std.testing.expectEqual(0, (try session.stats()).totalMessages);
        try session.switchSession(fork_id);
        try std.testing.expectEqualStrings("m2", graph.entries[graph.indexOf("m2").?].entryId);
        var loaded = try session.getMessages(a);
        defer loaded.deinit();
        try std.testing.expectEqualStrings("fork answer", loaded.entries[3].content);
        try std.testing.expectEqualStrings("second answer", tree.entries[3].content);
        try std.testing.expectEqualStrings("second answer", active.entries[2].content);
    }
    defer before.deinit();
    try std.testing.expectEqualStrings("Title λ", before.name);
    try std.testing.expectEqualStrings(original, before.session_id);
    try std.testing.expectEqualStrings("m4", before.leaf.?);
    try std.testing.expectEqualStrings("draft", before.entries[2].label.?);
    try std.testing.expectEqualStrings("testing", before.entries[1].model.?);
    try std.testing.expectEqualStrings("m2", before.entries[2].parent_id.?);
}

test "SDK bounded branch copy keeps active, inclusive non-user and explicit root selections distinct" {
    const t = std.testing;
    const a = t.allocator;
    const Tape = struct {
        events: [8]NativeSessionChange = undefined,
        count: usize = 0,

        fn lifecycle(_: ?*anyopaque, _: NativeLifecycleEvent) void {}

        fn committed(raw: ?*anyopaque, event: NativeSessionChange) void {
            const tape: *@This() = @ptrCast(@alignCast(raw.?));
            if (tape.count < tape.events.len) tape.events[tape.count] = event;
            tape.count += 1;
        }

        fn seed(owner: *AgentSession) !void {
            const tree = &owner.store.session;
            const root_id = try tree.appendMessage(null, "user", "shared", null, null);
            const left_id = try tree.appendMessage(root_id, "assistant", "left answer", null, null);
            _ = try tree.appendMessage(root_id, "assistant", "right sibling", null, null);
            _ = try tree.appendMessage(left_id, "user", "later left draft", null, null);
        }
    };
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var events: Tape = .{};
    const options: Options = .{
        .client = mock.client(),
        .id = "owned-selected-copy",
        .native_extension = .{
            .id = "copy.fixture",
            .manifest = "{\"id\":\"copy.fixture\",\"version\":2,\"capabilities\":[\"lifecycle\",\"session-transitions\"]}",
            .context = &events,
            .receive = Tape.lifecycle,
            .observe_session = Tape.committed,
        },
    };
    var active = try createAgentSession(a, t.io, options);
    defer active.deinit();
    try Tape.seed(&active);
    var prior = try active.getEntries(a);
    defer prior.deinit();
    try active.copyBranch(.active);
    var current = try active.getMessages(a);
    defer current.deinit();
    try t.expectEqual(@as(usize, 3), current.entries.len);
    try t.expectEqualStrings("m4", current.leaf.?);
    try t.expectEqualStrings("m1", current.entries[1].parent_id.?);
    try t.expectEqualStrings("m2", current.entries[2].parent_id.?);
    try t.expect(active.store.session.entry("m3") == null);
    try t.expectEqualStrings("right sibling", prior.entries[2].content);

    var explicit = try createAgentSession(a, t.io, options);
    defer explicit.deinit();
    try Tape.seed(&explicit);
    try explicit.copyBranch(.{ .inclusive_entry = "m3" });
    var copied_branch = try explicit.getMessages(a);
    defer copied_branch.deinit();
    try t.expectEqual(@as(usize, 2), copied_branch.entries.len);
    try t.expectEqualStrings("m3", copied_branch.leaf.?);
    try t.expectEqualStrings("right sibling", copied_branch.entries[1].content);
    try t.expectEqualStrings("m1", copied_branch.entries[1].parent_id.?);
    try t.expect(explicit.store.session.entry("m2") == null and explicit.store.session.entry("m4") == null);

    var legacy = try createAgentSession(a, t.io, options);
    defer legacy.deinit();
    try Tape.seed(&legacy);
    try legacy.cloneSession();
    try t.expectEqual(@as(usize, 4), try legacy.getEntryCount());
    try t.expect(legacy.store.session.entry("m3") != null);
    try t.expectError(error.NotUserMessage, legacy.forkBefore(a, "m3"));
    const draft = try legacy.forkBefore(a, "m4");
    defer a.free(draft);
    try t.expectEqualStrings("later left draft", draft);
    try t.expectEqualStrings("m2", legacy.state().active_leaf.?);
    var move = try legacy.navigateTree(a, "m1");
    defer move.deinit();
    try t.expect(move.new_leaf == null and (try legacy.getEntryCount()) == 2);
    try t.expectError(error.EmptySession, legacy.copyBranch(.active));
    try legacy.copyBranch(.empty_root);
    try t.expect(legacy.state().active_leaf == null);
    try t.expectEqual(@as(usize, 0), try legacy.getEntryCount());
    try t.expectEqual(@as(usize, 6), events.count);
    try t.expectEqualSlices(NativeSessionChange, &.{ .cloned, .forked, .cloned, .forked, .tree_moved, .forked }, events.events[0..events.count]);
    try t.expect(mock.index == 0 and active.store.path == null and explicit.store.path == null and legacy.store.path == null);
}

test "SDK bounded branch copy refuses unknown, busy, queued and unallocatable copies before replacing the owner" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var failures = t.FailingAllocator.init(a, .{});
    var owner = try createAgentSession(failures.allocator(), t.io, .{ .client = mock.client(), .id = "copy-refusal-owner" });
    defer owner.deinit();
    const stored = &owner.store.session;
    _ = try stored.appendMessage(null, "user", "original root", null, null);
    _ = try stored.appendMessage("m1", "assistant", "inclusive answer", null, null);
    _ = try stored.appendMessage("m1", "assistant", "separate sibling", null, null);
    _ = try stored.appendMessage("m2", "user", "tip remains", null, null);

    const original = try stored.toJsonl(a);
    defer a.free(original);
    try t.expectError(error.UnknownEntry, owner.copyBranch(.{ .inclusive_entry = "" }));
    try t.expectError(error.UnknownEntry, owner.copyBranch(.{ .inclusive_entry = "../not-an-owned-entry" }));
    {
        owner.running = true;
        defer owner.running = false;
        owner.queue.begin(3);
        defer owner.queue.finish();
        try owner.followUp("pending");
        try t.expectError(error.AgentBusy, owner.copyBranch(.{ .inclusive_entry = "m2" }));
    }
    try t.expectEqual(@as(usize, 1), owner.pending());
    try t.expectError(error.PendingMessages, owner.copyBranch(.{ .inclusive_entry = "m2" }));
    try owner.clearQueue();
    {
        const fail_index = failures.fail_index;
        failures.fail_index = failures.alloc_index;
        defer failures.fail_index = fail_index;
        try t.expectError(error.OutOfMemory, owner.copyBranch(.{ .inclusive_entry = "m2" }));
    }
    try t.expect(failures.has_induced_failure);
    const after = try stored.toJsonl(a);
    defer a.free(after);
    try t.expectEqualStrings(original, after);
    try t.expectEqualStrings("m4", owner.state().active_leaf.?);
    try t.expectEqualStrings("separate sibling", stored.entry("m3").?.content);

    const oversize = try a.alloc(u8, max_branch_copy_bytes + 1);
    defer a.free(oversize);
    @memset(oversize, 'x');
    _ = try stored.appendMessage(null, "user", oversize, null, null);
    try t.expectError(error.BranchCopyLimit, owner.copyBranch(.active));
    try t.expectEqualStrings("m5", owner.state().active_leaf.?);
    try t.expectEqual(@as(usize, 5), try owner.getEntryCount());
    try owner.copyBranch(.{ .inclusive_entry = "m2" });
    try t.expectEqualStrings("m2", owner.state().active_leaf.?);
    try t.expectEqual(@as(usize, 2), try owner.getEntryCount());
    try t.expect(stored.entry("m3") == null and stored.entry("m5") == null);
    try t.expect(mock.index == 0 and owner.store.path == null);
}

test "SDK bounded branch copy counts authored Pi text that is not displayed separately" {
    const t = std.testing;
    const a = t.allocator;
    const shared_rows = 64;
    const block_len = 64 * 1024 - 512;
    const authored_tail = 31721;
    const OwnedPiBranchLimitWitness = struct {
        forks: usize = 0,
        changes: usize = 0,
        last: ?NativeSessionChange = null,
        requests: usize = 0,

        fn lifecycle(_: ?*anyopaque, _: NativeLifecycleEvent) void {}

        fn before(raw: ?*anyopaque, operation: NativeSessionOperation) NativeSessionDecision {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (operation != .fork) return .refuse;
            self.forks += 1;
            return .permit;
        }

        fn committed(raw: ?*anyopaque, change: NativeSessionChange) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.changes += 1;
            self.last = change;
        }

        fn reject(raw: *anyopaque) anyerror!ai.ModelResponse {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.requests += 1;
            return error.UnexpectedBranchCopyRequest;
        }

        fn complete(raw: *anyopaque, _: Allocator, _: []const ai.ChatMessage, _: []const u8) anyerror!ai.ModelResponse {
            return reject(raw);
        }

        fn stream(raw: *anyopaque, _: Allocator, _: []const ai.ChatMessage, _: []const u8, _: @import("ai/sse.zig").Sink) anyerror!ai.ModelResponse {
            return reject(raw);
        }

        fn writeReply(writer: *Io.Writer, id: []const u8, parent: []const u8, body: []const u8) !void {
            try writer.print("{{\"type\":\"message\",\"id\":\"{s}\",\"parentId\":\"{s}\",\"message\":{{\"role\":\"assistant\",\"stopReason\":\"stop\",\"content\":[{{\"type\":\"text\",\"text\":\"", .{ id, parent });
            try writer.writeAll(body);
            try writer.writeAll("\"},{\"type\":\"image\",\"data\":\"AA==\",\"mimeType\":\"image/png\"}]}}\n");
        }

        fn sizes(stored: *const agent.Session, selected: []const u8) !struct { ordinary: usize, authored: usize } {
            var ordinary = stored.cwd.len + stored.name.len;
            var authored: usize = 0;
            var tip: ?[]const u8 = selected;
            for (0..shared_rows + 2) |_| {
                const row = stored.entry(tip orelse return error.TestUnexpectedResult) orelse return error.TestUnexpectedResult;
                ordinary += row.id.len + row.role.len + row.content.len;
                if (row.parent_id) |parent| ordinary += parent.len;
                if (row.projected_assistant_rpc_text) |text| authored += text.len;
                tip = row.parent_id;
            }
            try t.expect(tip == null);
            return .{ .ordinary = ordinary, .authored = authored };
        }
    };

    var probe: OwnedPiBranchLimitWitness = .{};
    var faults = t.FailingAllocator.init(a, .{});
    var owner = try createAgentSession(faults.allocator(), t.io, .{
        .id = "bounded-copy-owner",
        .cwd = ".",
        .client = .{ .ptr = &probe, .completeFn = OwnedPiBranchLimitWitness.complete, .streamFn = OwnedPiBranchLimitWitness.stream },
        .native_extension = .{
            .id = "branch.bound",
            .manifest = "{\"id\":\"branch.bound\",\"version\":2,\"capabilities\":[\"lifecycle\",\"session-preflight\",\"session-transitions\"]}",
            .context = &probe,
            .receive = OwnedPiBranchLimitWitness.lifecycle,
            .before_session_transition = OwnedPiBranchLimitWitness.before,
            .observe_session = OwnedPiBranchLimitWitness.committed,
        },
    });
    defer owner.deinit();

    const body = try a.alloc(u8, block_len);
    defer a.free(body);
    @memset(body, 'x');
    {
        var archive: Io.Writer.Allocating = .init(a);
        defer archive.deinit();
        try archive.writer.writeAll(
            \\{"type":"session","version":3,"id":"owned-branch-fixture","cwd":"foreign-fixture"}
            \\{"type":"message","id":"root","parentId":null,"message":{"role":"user","content":"hello"}}
        );
        try archive.writer.writeByte('\n');
        var ids: [shared_rows][4]u8 = undefined;
        var parent: []const u8 = "root";
        for (&ids, 0..) |*slot, i| {
            const id = try std.fmt.bufPrint(slot, "r{d:0>3}", .{i});
            try OwnedPiBranchLimitWitness.writeReply(&archive.writer, id, parent, body);
            parent = id;
        }
        // Identical stored text and one extra identifier byte on the right.
        try OwnedPiBranchLimitWitness.writeReply(&archive.writer, "left", parent, body[0..authored_tail]);
        try OwnedPiBranchLimitWitness.writeReply(&archive.writer, "right", parent, body[0..authored_tail]);
        try owner.importJsonl(archive.written(), .tree);
    }

    const stored = &owner.store.session;
    try t.expect(stored.parent_session == null and owner.store.path == null and !stored.foreign_source);
    try t.expectEqualStrings(".", stored.cwd);
    try t.expectEqual(@as(usize, 1), probe.changes);
    try t.expectEqual(@as(?NativeSessionChange, .imported), probe.last);
    const left = try OwnedPiBranchLimitWitness.sizes(stored, "left");
    const right = try OwnedPiBranchLimitWitness.sizes(stored, "right");
    try t.expectEqual(@as(usize, 4193257), left.authored);
    try t.expectEqual(left.authored, right.authored);
    try t.expectEqual(left.ordinary + 1, right.ordinary);
    try t.expectEqual(@as(usize, max_branch_copy_bytes), left.ordinary + left.authored);
    try t.expectEqual(@as(usize, max_branch_copy_bytes + 1), right.ordinary + right.authored);
    try t.expect(right.ordinary < max_branch_copy_bytes);

    const before = try owner.checkpointActiveHistory();
    const previous_id = try a.dupe(u8, owner.state().session_id);
    defer a.free(previous_id);
    {
        const index = faults.alloc_index;
        const previous_fail_index = faults.fail_index;
        faults.fail_index = index;
        defer faults.fail_index = previous_fail_index;
        try t.expectError(error.BranchCopyLimit, owner.copyBranch(.active));
        try t.expectError(error.BranchCopyLimit, owner.copyBranch(.{ .inclusive_entry = "right" }));
        try t.expectEqual(index, faults.alloc_index);
        try t.expect(!faults.has_induced_failure);
    }
    try t.expectEqualStrings(previous_id, owner.state().session_id);
    try t.expectEqualStrings("right", owner.state().active_leaf.?);
    try t.expectEqualDeep(before, try owner.checkpointActiveHistory());
    try t.expectEqual(@as(usize, shared_rows + 3), try owner.getEntryCount());
    try t.expect(stored.entry("left") != null and !owner.state().running and owner.pending() == 0);
    try t.expectEqual(@as(usize, 0), probe.forks);
    try t.expectEqual(@as(usize, 1), probe.changes);

    try owner.copyBranch(.{ .inclusive_entry = "left" });
    try t.expectEqual(@as(usize, 1), probe.forks);
    try t.expectEqual(@as(usize, 2), probe.changes);
    try t.expectEqual(@as(?NativeSessionChange, .forked), probe.last);
    try t.expectEqualStrings("left", owner.state().active_leaf.?);
    try t.expectEqual(@as(usize, shared_rows + 2), try owner.getEntryCount());
    try t.expect(stored.entry("right") == null and owner.store.path == null);
    const retained = stored.entry("left").?;
    try t.expectEqualStrings("r063", retained.parent_id.?);
    try t.expectEqualStrings(body[0..authored_tail], retained.projected_assistant_rpc_text.?);
    try t.expectEqualStrings(body[0..authored_tail], retained.content[0..authored_tail]);
    try t.expectEqualStrings("[image omitted]", retained.content[authored_tail..]);
    try t.expectError(error.StaleActiveHistoryCheckpoint, owner.getActiveEntriesSinceCheckpoint(a, before));
    try t.expectEqual(@as(usize, 0), probe.requests);
}

test "embedded lifecycle blocks reentrancy and crossing queues" {
    const a = std.testing.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a,
        \\[{"content":"at limit"}]
    );
    defer mock.deinit(a);
    var session = try createAgentSession(a, std.testing.io, .{ .client = mock.client(), .max_turns = 1 });
    defer session.deinit();
    try std.testing.expectError(error.PersistenceDisabled, session.switchSession("unused"));
    const Callback = struct {
        fn run(ctx: ?*anyopaque, event: Event) void {
            if (event.kind != .text_delta) return;
            const owner: *AgentSession = @ptrCast(@alignCast(ctx.?));
            std.testing.expectError(error.AgentBusy, owner.cloneSession()) catch @panic("re-entered clone");
            std.testing.expectError(error.AgentBusy, owner.navigateTree(owner.gpa, "m1")) catch @panic("re-entered navigation");
            std.testing.expectError(error.AgentBusy, owner.previewTreeNavigation(owner.gpa, "m1")) catch @panic("re-entered tree preview");
            std.testing.expectError(error.AgentBusy, owner.getTree(owner.gpa)) catch @panic("re-entered tree");
            std.testing.expectError(error.AgentBusy, owner.getEntries(owner.gpa)) catch @panic("re-entered history");
            std.testing.expectError(error.AgentBusy, owner.getEntryCount()) catch @panic("re-entered count");
            std.testing.expectError(error.AgentBusy, owner.getLeafEntry(owner.gpa)) catch @panic("re-entered leaf");
            std.testing.expectError(error.AgentBusy, owner.getEntry(owner.gpa, "m1")) catch @panic("re-entered entry");
            std.testing.expectError(error.AgentBusy, owner.getLabel(owner.gpa, "m1")) catch @panic("re-entered label");
            std.testing.expectError(error.AgentBusy, owner.getBranch(owner.gpa, null)) catch @panic("re-entered branch");
            std.testing.expectError(error.AgentBusy, owner.getChildren(owner.gpa, null)) catch @panic("re-entered children");
            owner.followUp("pending") catch @panic("queue failed");
        }
    };
    var answer = try session.prompt("test", .{ .receive = Callback.run, .context = &session });
    defer answer.deinit(a);
    try std.testing.expect(answer.hit_turn_limit);
    try std.testing.expectEqual(1, session.pending());
    try std.testing.expectError(error.PendingMessages, session.newSession());
    try std.testing.expectError(error.PendingMessages, session.compact(.{}));
    try std.testing.expectError(error.PendingMessages, session.selectLeaf("m1"));
    try std.testing.expectError(error.PendingMessages, session.navigateTree(a, "m1"));
    try std.testing.expectError(error.PendingMessages, session.forkBefore(a, "m1"));
    try std.testing.expectError(error.PendingMessages, session.switchSession("unused"));
    try std.testing.expectError(error.PendingMessages, session.setThinkingLevel("low"));
    try std.testing.expectError(error.PendingMessages, session.sendCustomMessage(.{ .custom_type = "note", .content = "hold", .display = false }));
    try session.clearQueue();
    try session.newSession();
    try std.testing.expect(try session.compact(.{}) == null);
}

test "SDK validates opt-ins and copies an image queue without exposing payloads" {
    const Fixture = struct {
        session: *AgentSession,
        queued: ?QueueSnapshot = null,
        err: ?anyerror = null,

        fn receive(raw: ?*anyopaque, e: Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (e.kind != .user or self.queued != null or self.err != null) return;
            self.add() catch |err| {
                self.err = err;
            };
        }

        fn add(self: *@This()) !void {
            try self.session.steer("one");
            try self.session.queueInput(.steer, .{ .text = "two", .images = &.{"GIF89a0000"} });
            try self.session.followUp("after");
            self.queued = try self.session.getQueue(std.testing.allocator);
        }
    };
    const t = std.testing;
    var mock = try ai.mock.MockModel.loadFromJson(t.allocator,
        \\[{"content":"first","expect":{"last_images":1}},
        \\ {"content":"second","expect":{"last_images":1,"last_contains":"two","roles":["assistant","user","user"]}},
        \\ {"content":"third","expect":{"last_images":0,"last_contains":"after"}}]
    );
    defer mock.deinit(t.allocator);
    const input = Input{ .images = &.{"GIF89a0000"} };
    var plain = try createAgentSession(t.allocator, t.io, .{ .client = mock.client() });
    defer plain.deinit();
    try t.expectError(error.ImagesBlocked, plain.promptInput(input, null));
    try t.expectError(error.ImagesBlocked, plain.queueInput(.followUp, input));
    var s = try createAgentSession(t.allocator, t.io, .{ .client = mock.client(), .allow_images = true, .steering_mode = .all });
    defer s.deinit();
    try t.expectError(error.UnsupportedImage, s.promptInput(.{ .images = &.{"abc"} }, null));
    try t.expectEqual(QueueMode.all, s.queueMode(.steer));
    try t.expectEqual(QueueMode.@"one-at-a-time", s.queueMode(.followUp));
    var fixture = Fixture{ .session = &s };
    defer if (fixture.queued) |*snapshot| snapshot.deinit();
    var result = try s.promptInput(input, .{ .context = &fixture, .receive = Fixture.receive });
    defer result.deinit(t.allocator);
    if (fixture.err) |err| return err;
    try t.expectEqual(3, result.turns);
    try t.expectEqualStrings("third", result.final_text);
    try t.expectEqual(0, s.pending());
    s.setQueueMode(.steer, .@"one-at-a-time");
    try t.expectEqual(QueueMode.@"one-at-a-time", s.queueMode(.steer));
    try t.expectEqualStrings("two", fixture.queued.?.steering[1]);
    try t.expectEqualStrings("after", fixture.queued.?.follow_up[0]);
    const json = try s.exportJsonl(t.allocator);
    defer t.allocator.free(json);
    try t.expectEqual(2, std.mem.count(u8, json, "omitted from history"));
    try t.expect(std.mem.indexOf(u8, json, "R0lGODlh") == null);
}

test "SDK atomically takes pending draft text without consuming the active turn" {
    const t = std.testing;
    const Fixture = struct {
        session: *AgentSession,
        removed: ?QueueSnapshot = null,
        failed: ?anyerror = null,

        fn receive(raw: ?*anyopaque, e: Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (e.kind != .user or self.removed != null or self.failed != null) return;
            self.check() catch |err| {
                self.failed = err;
            };
        }

        fn check(self: *@This()) !void {
            try self.session.steer("earlier α draft");
            try self.session.queueInput(.steer, .{ .text = "second draft", .images = &.{"GIF89a0000"} });
            try self.session.followUp("later draft");
            try self.session.queueInput(.followUp, .{ .images = &.{"GIF89a0000"} });
            var zero: [0]u8 = undefined;
            var no_space = std.heap.FixedBufferAllocator.init(&zero);
            try t.expectError(error.OutOfMemory, self.session.takePendingQueue(no_space.allocator()));
            try t.expectEqual(@as(usize, 4), self.session.pending());
            var seen = try self.session.getQueue(t.allocator);
            defer seen.deinit();
            try t.expectEqualStrings("earlier α draft", seen.steering[0]);
            try t.expectEqualStrings("second draft", seen.steering[1]);
            try t.expectEqualStrings("later draft", seen.follow_up[0]);
            try t.expectEqualStrings("", seen.follow_up[1]);
            self.removed = try self.session.takePendingQueue(t.allocator);
            try t.expectEqual(@as(usize, 0), self.session.pending());
            try t.expect(self.session.state().running);
        }
    };
    var mock = try ai.mock.MockModel.loadFromJson(t.allocator,
        \\[{"content":"only current reply","expect":{"last_images":0,"last_contains":"original prompt"}}]
    );
    defer mock.deinit(t.allocator);
    var session = try createAgentSession(t.allocator, t.io, .{ .client = mock.client(), .allow_images = true });
    defer session.deinit();
    var fixture = Fixture{ .session = &session };
    defer if (fixture.removed) |*snapshot| snapshot.deinit();
    var result = try session.prompt("original prompt", .{ .context = &fixture, .receive = Fixture.receive });
    defer result.deinit(t.allocator);
    if (fixture.failed) |err| return err;
    try t.expectEqual(@as(usize, 1), result.turns);
    try t.expectEqualStrings("only current reply", result.final_text);
    const removed = fixture.removed orelse return error.MissingQueueSnapshot;
    try t.expectEqual(@as(usize, 2), removed.steering.len);
    try t.expectEqual(@as(usize, 2), removed.follow_up.len);
    try t.expectEqualStrings("earlier α draft", removed.steering[0]);
    try t.expectEqualStrings("second draft", removed.steering[1]);
    try t.expectEqualStrings("later draft", removed.follow_up[0]);
    try t.expectEqualStrings("", removed.follow_up[1]);
    var now_empty = try session.takePendingQueue(t.allocator);
    defer now_empty.deinit();
    try t.expectEqual(@as(usize, 0), now_empty.steering.len + now_empty.follow_up.len);
    const stats = try session.stats();
    try t.expectEqual(@as(usize, 1), stats.userMessages);
}

test "SDK pulls plain text from one queue lane without losing images or the active turn" {
    const t = std.testing;
    const Fixture = struct {
        session: *AgentSession,
        result: ?QueueSnapshot = null,
        failure: ?anyerror = null,

        fn receive(raw: ?*anyopaque, event: Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (event.kind != .user or self.result != null or self.failure != null) return;
            self.exercise() catch |err| {
                self.failure = err;
            };
        }

        fn ownedBytes(self: *@This()) usize {
            const queue = &self.session.queue;
            queue.mu.lockUncancelable(queue.io);
            defer queue.mu.unlock(queue.io);
            return queue.bytes;
        }

        fn exercise(self: *@This()) !void {
            const image = "GIF89a0000";
            const first = "plain first";
            const second = "plain second";
            try self.session.steer(first);
            try self.session.queueInput(.steer, .{ .text = "first picture", .images = &.{image} });
            try self.session.steer(second);
            try self.session.queueInput(.steer, .{ .text = "second picture", .images = &.{image} });
            try self.session.followUp("other lane text");
            try self.session.queueInput(.followUp, .{ .images = &.{image} });

            var status = std.heap.ArenaAllocator.init(t.allocator);
            defer status.deinit();
            const capture = status.allocator();
            const before = (try self.session.queue.snapshotSince(capture, 0)).?;
            const original_bytes = self.ownedBytes();
            var zero: [0]u8 = undefined;
            var no_space = std.heap.FixedBufferAllocator.init(&zero);
            try t.expectError(error.OutOfMemory, self.session.takePendingTextDrafts(no_space.allocator(), .steer));
            try t.expectEqual(@as(usize, 6), self.session.pending());
            try t.expectEqual(original_bytes, self.ownedBytes());
            try t.expect(try self.session.queue.snapshotSince(capture, before.revision) == null);

            self.result = try self.session.takePendingTextDrafts(t.allocator, .steer);
            try t.expectEqual(@as(usize, 4), self.session.pending());
            try t.expect(self.session.state().running);
            try t.expect(!self.session.queue.aborted());
            try t.expectEqual(original_bytes - first.len - second.len, self.ownedBytes());
            const after = (try self.session.queue.snapshotSince(capture, before.revision)).?;
            try t.expectEqual(before.revision + 1, after.revision);
            try t.expectEqual(@as(usize, 2), after.pending.steering.len);
            try t.expectEqualStrings("first picture", after.pending.steering[0]);
            try t.expectEqualStrings("second picture", after.pending.steering[1]);
            try t.expectEqual(@as(usize, 2), after.pending.followUp.len);
            try t.expectEqualStrings("other lane text", after.pending.followUp[0]);
            try t.expectEqualStrings("", after.pending.followUp[1]);
            var no_text = try self.session.takePendingTextDrafts(no_space.allocator(), .steer);
            defer no_text.deinit();
            try t.expectEqual(@as(usize, 0), no_text.steering.len + no_text.follow_up.len);
            try t.expect(try self.session.queue.snapshotSince(capture, after.revision) == null);
        }
    };

    var mock = try ai.mock.MockModel.loadFromJson(t.allocator,
        \\[{"content":"current","expect":{"last_images":0,"last_contains":"active request"}},
        \\ {"content":"first kept","expect":{"last_images":1,"last_contains":"first picture"}},
        \\ {"content":"second kept","expect":{"last_images":1,"last_contains":"second picture"}},
        \\ {"content":"text kept","expect":{"last_images":0,"last_contains":"other lane text"}},
        \\ {"content":"image-only kept","expect":{"last_images":1}}]
    );
    defer mock.deinit(t.allocator);
    var session = try createAgentSession(t.allocator, t.io, .{ .client = mock.client(), .allow_images = true, .stream = false });
    defer session.deinit();
    var fixture: Fixture = .{ .session = &session };
    defer if (fixture.result) |*batch| batch.deinit();
    var reply = try session.prompt("active request", .{ .context = &fixture, .receive = Fixture.receive });
    defer reply.deinit(t.allocator);
    if (fixture.failure) |err| return err;
    const drafts = fixture.result orelse return error.MissingQueueSnapshot;
    try t.expectEqual(@as(usize, 2), drafts.steering.len);
    try t.expectEqual(@as(usize, 0), drafts.follow_up.len);
    try t.expectEqualStrings("plain first", drafts.steering[0]);
    try t.expectEqualStrings("plain second", drafts.steering[1]);
    try t.expectEqual(@as(usize, 5), reply.turns);
    try t.expectEqual(@as(usize, 5), mock.index);
    try t.expectEqual(@as(usize, 0), session.pending());
    try t.expectEqual(@as(usize, 0), fixture.ownedBytes());
    try t.expectEqualStrings("image-only kept", reply.final_text);
}

test "SDK atomically recovers both plaintext lanes without taking attachments or claimed drafts" {
    const t = std.testing;
    const a = t.allocator;
    const PlainRecoveryWatch = struct {
        events: usize = 0,
        steering: usize = 0,
        follow_up: usize = 0,

        fn receive(raw: ?*anyopaque, pending_text: PendingQueueText) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.events += 1;
            self.steering = pending_text.steering.len;
            self.follow_up = pending_text.follow_up.len;
        }
    };
    const steering_one = "first plain steer";
    const steering_two = "second plain steer";
    const follow_one = "first plain follow-up";
    const long_follow = [_]u8{'x'} ** (8 * 1024);
    const image = "GIF89a0000";

    // Independently price the first lane and one second-lane copy. The long
    // final draft then takes a real, later backing allocation with resize off.
    const late_index = calibrated: {
        var backing = t.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
        var reference = std.heap.ArenaAllocator.init(backing.allocator());
        defer reference.deinit();
        const scratch = reference.allocator();
        const steering_rows = try scratch.alloc([]const u8, 2);
        steering_rows[0] = try scratch.dupe(u8, steering_one);
        steering_rows[1] = try scratch.dupe(u8, steering_two);
        const follow_rows = try scratch.alloc([]const u8, 2);
        follow_rows[0] = try scratch.dupe(u8, follow_one);
        const before_last = backing.alloc_index;
        follow_rows[1] = try scratch.dupe(u8, &long_follow);
        try t.expect(before_last > 0 and backing.alloc_index > before_last);
        break :calibrated before_last;
    };

    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var recovered = capture: {
        var watch: PlainRecoveryWatch = .{};
        var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .allow_images = true, .follow_up_mode = .all });
        defer live.deinit();
        try live.subscribePendingQueue(.{ .context = &watch, .receive = PlainRecoveryWatch.receive });
        live.queue.begin(0);
        defer live.queue.finish();

        try live.queueInput(.steer, .{ .text = "already claimed", .images = &.{image} });
        const claimed = (try live.queue.pop(false)) orelse return error.MissingClaimedFixture;
        defer claimed.deinit();
        const claimed_data = claimed.items[0].images[0].data.ptr;

        try live.steer(steering_one);
        try live.queueInput(.steer, .{ .text = "keep the steer attachment", .images = &.{image} });
        try live.steer(steering_two);
        try live.followUp(follow_one);
        try live.queueInput(.followUp, .{ .images = &.{image} });
        try live.followUp(&long_follow);

        const before = live.inspectPendingQueue(null).?;
        const before_events = watch.events;
        const before_bytes = live.queue.bytes;
        const first_address = @intFromPtr(live.queue.steering.pending.items[0].text.ptr);
        const steer_image = live.queue.steering.pending.items[1].images.ptr;
        const later_image = live.queue.follow.pending.items[1].images.ptr;
        var old = try live.getQueue(a);
        defer old.deinit();

        var refused = t.FailingAllocator.init(a, .{ .fail_index = late_index, .resize_fail_index = 0 });
        try t.expectError(error.OutOfMemory, live.takePendingPlainTextDrafts(refused.allocator()));
        try t.expect(refused.has_induced_failure);
        try t.expectEqual(late_index, refused.alloc_index);
        try t.expectEqual(refused.allocated_bytes, refused.freed_bytes);
        try t.expectEqualDeep(before, live.inspectPendingQueue(null).?);
        try t.expectEqual(before_events, watch.events);
        try t.expectEqual(before_bytes, live.queue.bytes);
        try t.expectEqual(first_address, @intFromPtr(live.queue.steering.pending.items[0].text.ptr));
        try t.expect(live.queue.steering.pending.items[1].images.ptr == steer_image);
        try t.expect(live.queue.follow.pending.items[1].images.ptr == later_image);
        var current = try live.getQueue(a);
        defer current.deinit();
        try t.expectEqualDeep(old.steering, current.steering);
        try t.expectEqualDeep(old.follow_up, current.follow_up);

        var result = try live.takePendingPlainTextDrafts(a);
        errdefer result.deinit();
        try t.expectEqual(@as(usize, 2), result.steering.len);
        try t.expectEqual(@as(usize, 2), result.follow_up.len);
        try t.expect(@intFromPtr(result.steering[0].ptr) != first_address);
        try t.expectEqual(before.revision + 1, live.inspectPendingQueue(null).?.revision);
        try t.expectEqual(before_events + 1, watch.events);
        try t.expectEqual(@as(usize, 1), watch.steering);
        try t.expectEqual(@as(usize, 1), watch.follow_up);
        try t.expectEqual(@as(usize, 2), live.pending());
        try t.expectEqualStrings("keep the steer attachment", live.queue.steering.pending.items[0].text);
        try t.expectEqualStrings("", live.queue.follow.pending.items[0].text);
        try t.expect(live.queue.steering.pending.items[0].images.ptr == steer_image);
        try t.expect(live.queue.follow.pending.items[0].images.ptr == later_image);
        try t.expectEqualStrings("already claimed", claimed.items[0].text);
        try t.expect(claimed.items[0].images[0].data.ptr == claimed_data);
        try t.expect(live.queue.busy() and !live.queue.aborted());
        try t.expect(live.queueMode(.steer) == .@"one-at-a-time" and live.queueMode(.followUp) == .all);

        var no_allocation = t.FailingAllocator.init(a, .{ .fail_index = 0 });
        var no_plain = try live.takePendingPlainTextDrafts(no_allocation.allocator());
        defer no_plain.deinit();
        try t.expect(no_plain.steering.len == 0 and no_plain.follow_up.len == 0);
        try t.expect(!no_allocation.has_induced_failure);
        try t.expectEqual(before.revision + 1, live.inspectPendingQueue(null).?.revision);
        try t.expectEqual(before_events + 1, watch.events);
        break :capture result;
    };
    defer recovered.deinit();
    try t.expectEqualStrings(steering_one, recovered.steering[0]);
    try t.expectEqualStrings(steering_two, recovered.steering[1]);
    try t.expectEqualStrings(follow_one, recovered.follow_up[0]);
    try t.expectEqualStrings(&long_follow, recovered.follow_up[1]);
    try t.expect(mock.index == 0);
}

test "SDK pending queue subscription observes committed drafts before old user delivery" {
    const t = std.testing;
    const a = t.allocator;
    const QueueNoticeTrace = struct {
        owner: *AgentSession,
        watching: bool,
        notices: usize = 0,
        registered_events: usize = 0,
        call_events: usize = 0,
        failure: ?anyerror = null,

        const ordinary = [_]agent.EventKind{ .user, .assistant, .user, .assistant, .user, .assistant, .done };
        const pending_frames = [_]PendingQueueText{
            .{ .steering = &.{"draft α"}, .follow_up = &.{} },
            .{ .steering = &.{ "draft α", "caption" }, .follow_up = &.{} },
            .{ .steering = &.{ "draft α", "caption" }, .follow_up = &.{""} },
            .{ .steering = &.{ "draft α", "caption" }, .follow_up = &.{ "", "later draft" } },
            .{ .steering = &.{}, .follow_up = &.{} },
            .{ .steering = &.{}, .follow_up = &.{} },
            .{ .steering = &.{"delivered steer"}, .follow_up = &.{} },
            .{ .steering = &.{"delivered steer"}, .follow_up = &.{"delivered follow"} },
            .{ .steering = &.{}, .follow_up = &.{"delivered follow"} },
            .{ .steering = &.{}, .follow_up = &.{} },
            .{ .steering = &.{}, .follow_up = &.{} },
        };

        fn equalText(expected: []const []const u8, actual: []const []const u8) !void {
            try t.expectEqual(expected.len, actual.len);
            for (expected, actual) |wanted, got| try t.expectEqualStrings(wanted, got);
        }

        fn notice(raw: ?*anyopaque, snapshot: PendingQueueText) void {
            const trace: *@This() = @ptrCast(@alignCast(raw.?));
            if (trace.failure != null) return;
            trace.checkNotice(snapshot) catch |err| {
                trace.failure = err;
            };
        }

        fn checkNotice(trace: *@This(), snapshot: PendingQueueText) !void {
            try t.expect(trace.watching and trace.notices < pending_frames.len);
            const expected = pending_frames[trace.notices];
            try equalText(expected.steering, snapshot.steering);
            try equalText(expected.follow_up, snapshot.follow_up);

            // These existing reads would deadlock if the observer held mu.
            var readback = try trace.owner.getQueue(a);
            defer readback.deinit();
            try equalText(snapshot.steering, readback.steering);
            try equalText(snapshot.follow_up, readback.follow_up);
            try t.expectEqual(snapshot.steering.len + snapshot.follow_up.len, trace.owner.pending());
            if (trace.notices == 0 or trace.notices + 1 == pending_frames.len) {
                try t.expectError(error.AgentBusy, trace.owner.unsubscribePendingQueue());
                try t.expectError(error.AgentBusy, trace.owner.subscribePendingQueue(.{ .context = trace, .receive = notice }));
                try t.expectError(error.AgentBusy, trace.owner.clearQueue());
            }
            trace.notices += 1;
        }

        fn registered(raw: ?*anyopaque, event: Event) void {
            const trace: *@This() = @ptrCast(@alignCast(raw.?));
            if (trace.failure != null) return;
            trace.checkRegistered(event) catch |err| {
                trace.failure = err;
            };
        }

        fn checkRegistered(trace: *@This(), event: Event) !void {
            try t.expect(trace.registered_events < ordinary.len);
            try t.expectEqual(trace.call_events, trace.registered_events);
            try t.expectEqual(ordinary[trace.registered_events], event.kind);
            if (event.kind == .user) {
                const expected: struct { text: []const u8, notices: usize } = switch (trace.registered_events) {
                    0 => .{ .text = "initial fixture", .notices = 0 },
                    2 => .{ .text = "delivered steer", .notices = 9 },
                    4 => .{ .text = "delivered follow", .notices = 10 },
                    else => return error.UnexpectedQueueFixtureUser,
                };
                try t.expectEqualStrings(expected.text, event.text);
                try t.expectEqual(if (trace.watching) expected.notices else 0, trace.notices);
            }
            trace.registered_events += 1;
        }

        fn call(raw: ?*anyopaque, event: Event) void {
            const trace: *@This() = @ptrCast(@alignCast(raw.?));
            if (trace.failure != null) return;
            trace.checkCall(event) catch |err| {
                trace.failure = err;
            };
        }

        fn checkCall(trace: *@This(), event: Event) !void {
            try t.expect(trace.call_events < ordinary.len);
            try t.expectEqual(trace.call_events + 1, trace.registered_events);
            try t.expectEqual(ordinary[trace.call_events], event.kind);
            trace.call_events += 1;
            if (trace.call_events != 1) return;

            try trace.owner.steer("draft α");
            try trace.owner.queueInput(.steer, .{ .text = "caption", .images = &.{"GIF89a0000"} });
            try trace.owner.queueInput(.followUp, .{ .images = &.{"GIF89a0000"} });
            try trace.owner.followUp("later draft");
            const before = trace.owner.inspectPendingQueue(null).?;
            var zero: [0]u8 = undefined;
            var no_space = std.heap.FixedBufferAllocator.init(&zero);
            try t.expectError(error.OutOfMemory, trace.owner.takePendingQueue(no_space.allocator()));
            try t.expectError(error.AgentBusy, trace.owner.clearQueue());
            try t.expect(trace.owner.inspectPendingQueue(before.revision) == null);
            try t.expectEqual(@as(usize, if (trace.watching) 4 else 0), trace.notices);

            var removed = try trace.owner.takePendingQueue(a);
            defer removed.deinit();
            try equalText(&.{ "draft α", "caption" }, removed.steering);
            try equalText(&.{ "", "later draft" }, removed.follow_up);
            var empty = try trace.owner.takePendingQueue(a);
            defer empty.deinit();
            try t.expectEqual(@as(usize, 0), empty.steering.len + empty.follow_up.len);
            try trace.owner.steer("delivered steer");
            try trace.owner.followUp("delivered follow");
        }
    };

    // Run the same real legacy listener contract with and without the opt-in.
    for ([_]bool{ false, true }) |watching| {
        var mock = try ai.mock.MockModel.loadFromJson(a,
            \\[{"content":"initial reply","expect":{"last_images":0,"last_contains":"initial fixture"}},
            \\ {"content":"steering reply","expect":{"last_images":0,"last_contains":"delivered steer"}},
            \\ {"content":"surviving reply","expect":{"last_images":0,"last_contains":"delivered follow"}}]
        );
        defer mock.deinit(a);
        var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "owned-queue-notification-fixture", .allow_images = true, .stream = false });
        defer live.deinit();
        var trace: QueueNoticeTrace = .{ .owner = &live, .watching = watching };
        const ordinary_token = try live.subscribe(.{ .context = &trace, .receive = QueueNoticeTrace.registered });
        if (watching) try live.subscribePendingQueue(.{ .context = &trace, .receive = QueueNoticeTrace.notice });
        try t.expectEqual(@as(usize, 0), trace.notices);

        var reply = try live.prompt("initial fixture", .{ .context = &trace, .receive = QueueNoticeTrace.call });
        defer reply.deinit(a);
        if (trace.failure) |err| return err;
        try t.expectEqualStrings("surviving reply", reply.final_text);
        try t.expectEqual(@as(usize, 3), reply.turns);
        try t.expectEqual(@as(usize, 3), mock.index);
        try t.expectEqual(QueueNoticeTrace.ordinary.len, trace.registered_events);
        try t.expectEqual(QueueNoticeTrace.ordinary.len, trace.call_events);
        try t.expectEqual(@as(usize, if (watching) 10 else 0), trace.notices);

        const empty_revision = live.inspectPendingQueue(null).?.revision;
        try live.clearQueue();
        if (trace.failure) |err| return err;
        try t.expect(live.inspectPendingQueue(empty_revision) == null);
        try t.expectEqual(@as(usize, if (watching) QueueNoticeTrace.pending_frames.len else 0), trace.notices);
        try t.expectEqual(watching, try live.unsubscribePendingQueue());
        try t.expect(live.unsubscribe(ordinary_token));
        try t.expect(live.store.path == null);
    }
}

test "SDK pending queue subscription retains borrowed rows across legacy reentry and saturation" {
    const t = std.testing;
    const a = t.allocator;
    const SaturatedQueueNoticeProbe = struct {
        owner: *AgentSession,
        notifications: usize = 0,
        in_notice: bool = false,
        failure: ?anyerror = null,

        fn receive(raw: ?*anyopaque, snapshot: PendingQueueText) void {
            const probe: *@This() = @ptrCast(@alignCast(raw.?));
            if (probe.failure != null) return;
            if (probe.in_notice) {
                probe.failure = error.NestedQueueNotification;
                return;
            }
            probe.in_notice = true;
            defer probe.in_notice = false;
            probe.observe(snapshot) catch |err| {
                probe.failure = err;
            };
        }

        fn observe(probe: *@This(), snapshot: PendingQueueText) !void {
            const stage = probe.notifications;
            probe.notifications += 1;
            var current = try probe.owner.getQueue(a);
            defer current.deinit();
            try t.expectEqualDeep(current.steering, snapshot.steering);
            try t.expectEqualDeep(current.follow_up, snapshot.follow_up);
            if (stage > 1) return;
            try t.expectEqual(@as(usize, 1), snapshot.steering.len);
            try t.expectEqualStrings("original pending fixture", snapshot.steering[0]);
            if (stage == 0) {
                try t.expectEqual(@as(usize, 0), snapshot.follow_up.len);
                // Defensive contrast only: this is outside the read-only
                // callback contract, but the legacy active call really commits.
                try probe.owner.followUp("nested pending fixture");
                try t.expectEqual(@as(usize, 1), probe.notifications);
                try t.expectEqual(@as(usize, 0), snapshot.follow_up.len);
                try t.expectEqualStrings("original pending fixture", snapshot.steering[0]);
            } else {
                try t.expectEqual(@as(usize, 1), snapshot.follow_up.len);
                try t.expectEqualStrings("nested pending fixture", snapshot.follow_up[0]);
                var taken = try probe.owner.takePendingQueue(a);
                defer taken.deinit();
                try t.expectEqualDeep(snapshot.steering, taken.steering);
                try t.expectEqualDeep(snapshot.follow_up, taken.follow_up);
                try t.expectEqual(@as(usize, 0), probe.owner.pending());
                try t.expectEqualStrings("nested pending fixture", snapshot.follow_up[0]);
            }
        }
    };

    var faults = t.FailingAllocator.init(a, .{});
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(faults.allocator(), t.io, .{ .client = mock.client(), .id = "bounded-queue-observer-fixture" });
    defer live.deinit();
    var probe: SaturatedQueueNoticeProbe = .{ .owner = &live };
    const listener: PendingQueueListener = .{ .context = &probe, .receive = SaturatedQueueNoticeProbe.receive };
    {
        const old_fail = faults.fail_index;
        faults.fail_index = faults.alloc_index;
        defer faults.fail_index = old_fail;
        try t.expectError(error.OutOfMemory, live.subscribePendingQueue(listener));
        try t.expect(!try live.unsubscribePendingQueue());
    }
    try live.subscribePendingQueue(listener);
    try t.expectError(error.PendingQueueListenerAlreadyRegistered, live.subscribePendingQueue(listener));
    try t.expectEqual(@as(usize, 0), probe.notifications);

    live.queue.mu.lockUncancelable(t.io);
    live.queue.revision = std.math.maxInt(u64);
    live.queue.mu.unlock(t.io);
    {
        live.running = true;
        defer live.running = false;
        live.queue.begin(0);
        defer live.queue.finish();
        try live.steer("original pending fixture");
        if (probe.failure) |err| return err;
        try t.expectEqual(@as(usize, 2), probe.notifications);
        try t.expectEqual(@as(usize, 0), live.pending());
        // The second, unsupported mutation cannot force a recursion loop or
        // turn a subsequent invalid enqueue into a notification.
        try t.expectError(error.EmptyPrompt, live.steer(""));
        try t.expectEqual(@as(usize, 2), probe.notifications);
        try live.followUp("to be aborted");
        try t.expect(live.abort());
        try t.expectEqual(@as(usize, 4), probe.notifications);
        try t.expectEqual(@as(usize, 0), live.pending());
    }

    try live.queue.push(.steer, "to be moved", false);
    try live.queue.push(.followUp, "earlier follow-up", false);
    try t.expectEqual(@as(usize, 1), try live.movePendingLane(.steer, .followUp));
    const oldest = (try live.takeFrontPendingTextDraft(a, .followUp)) orelse return error.MissingQueueFixtureText;
    defer a.free(oldest);
    try t.expectEqualStrings("earlier follow-up", oldest);
    var remaining = try live.takePendingTextDrafts(a, .followUp);
    defer remaining.deinit();
    try t.expectEqual(@as(usize, 1), remaining.follow_up.len);
    try t.expectEqualStrings("to be moved", remaining.follow_up[0]);
    try live.queue.push(.steer, "to be discarded", false);
    try t.expectEqual(@as(usize, 1), live.discardPendingLane(.steer));
    try t.expectEqual(@as(usize, 0), live.discardPendingLane(.steer));
    if (probe.failure) |err| return err;
    try t.expectEqual(@as(usize, 11), probe.notifications);
    try t.expectEqual(@as(u64, std.math.maxInt(u64)), live.inspectPendingQueue(null).?.revision);
    try t.expectEqual(@as(usize, 0), live.pending());
    try t.expect(try live.unsubscribePendingQueue());
    try live.clearQueue();
    try t.expectEqual(@as(usize, 11), probe.notifications);
    // Deinit also releases a later registration silently, not through a callback.
    try live.subscribePendingQueue(listener);
    try t.expect(mock.index == 0 and live.store.path == null);
}

test "SDK discards one pending lane without revoking an already claimed batch" {
    const t = std.testing;
    const a = t.allocator;
    const FixtureAccounting = struct {
        fn bytes(owner: *AgentSession) usize {
            const queue = &owner.queue;
            queue.mu.lockUncancelable(queue.io);
            defer queue.mu.unlock(queue.io);
            return queue.bytes;
        }
    };

    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{
        .client = mock.client(),
        .id = "fictional-lane-discard",
        .allow_images = true,
    });
    defer live.deinit();

    live.setQueueMode(.steer, .@"one-at-a-time");
    live.setQueueMode(.followUp, .all);
    live.running = true;
    defer {
        live.running = false;
    }
    live.queue.begin(1);
    defer live.queue.finish();

    const image = "GIF89a0000";
    try live.queueInput(.steer, .{ .text = "claimed fixture", .images = &.{image} });
    try live.steer("discarded plain draft");
    try live.queueInput(.steer, .{ .text = "discarded picture draft", .images = &.{image} });
    try live.followUp("other first");
    try live.queueInput(.followUp, .{ .text = "other second", .images = &.{image} });
    const claimed = (try live.queue.pop(false)) orelse return error.MissingClaimedFixture;
    defer claimed.deinit();
    try t.expectEqual(@as(usize, 1), claimed.items.len);
    try t.expectEqual(@as(usize, 1), claimed.items[0].images.len);
    const image_bytes = ai.images.encodedSize(claimed.items[0].images);

    const before = live.inspectPendingQueue(null) orelse return error.MissingQueueInventory;
    try t.expectEqualDeep(QueueLaneInventory{ .text_only = 1, .with_attachments = 1 }, before.steering);
    try t.expectEqualDeep(QueueLaneInventory{ .text_only = 1, .with_attachments = 1 }, before.follow_up);
    const follow_bytes = "other first".len + "other second".len + image_bytes;
    const steer_bytes = "discarded plain draft".len + "discarded picture draft".len + image_bytes;
    try t.expectEqual(follow_bytes + steer_bytes, FixtureAccounting.bytes(&live));
    try t.expectError(error.AgentBusy, live.clearQueue());

    try t.expectEqual(@as(usize, 2), live.discardPendingLane(.steer));
    const after = live.inspectPendingQueue(before.revision) orelse return error.MissingQueueInventory;
    try t.expectEqual(before.revision + 1, after.revision);
    try t.expectEqualDeep(QueueLaneInventory{ .text_only = 0, .with_attachments = 0 }, after.steering);
    try t.expectEqualDeep(before.follow_up, after.follow_up);
    try t.expectEqual(follow_bytes, FixtureAccounting.bytes(&live));
    try t.expectEqualStrings("claimed fixture", claimed.items[0].text);
    try t.expectEqual(image_bytes, ai.images.encodedSize(claimed.items[0].images));
    try t.expect(live.state().running and live.queue.busy() and !live.queue.aborted() and !live.isRetrying());
    try t.expectEqual(.@"one-at-a-time", live.queueMode(.steer));
    try t.expectEqual(.all, live.queueMode(.followUp));

    try t.expectEqual(@as(usize, 0), live.discardPendingLane(.steer));
    try t.expect(live.inspectPendingQueue(after.revision) == null);
    const surviving = (try live.queue.pop(true)) orelse return error.MissingSurvivingFixture;
    defer surviving.deinit();
    try t.expectEqual(@as(usize, 2), surviving.items.len);
    try t.expectEqualStrings("other first", surviving.items[0].text);
    try t.expectEqualStrings("other second", surviving.items[1].text);
    try t.expectEqual(@as(usize, 1), surviving.items[1].images.len);
    try t.expectEqual(@as(usize, 0), FixtureAccounting.bytes(&live));
    try t.expectEqual(@as(usize, 0), mock.index);
    try t.expect(live.store.path == null);
}

test "SDK moves idle pending drafts in FIFO order without copying payloads or losing them on failure" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var failures = t.FailingAllocator.init(a, .{});
    var live = try createAgentSession(failures.allocator(), t.io, .{
        .client = mock.client(),
        .id = "fictional-lane-move",
        .allow_images = true,
    });
    defer live.deinit();

    live.setQueueMode(.steer, .@"one-at-a-time");
    live.setQueueMode(.followUp, .all);
    var claimed: ?agent.inbox.Batch = null;
    defer if (claimed) |batch| batch.deinit();
    var destination_count: usize = undefined;
    {
        live.running = true;
        defer {
            live.running = false;
        }
        live.queue.begin(1);
        defer live.queue.finish();
        const image = "GIF89a0000";
        try live.queueInput(.steer, .{ .text = "claimed fixture", .images = &.{image} });
        claimed = (try live.queue.pop(false)) orelse return error.MissingClaimedFixture;
        try live.followUp("destination first");
        try live.followUp("destination second");
        destination_count = live.queue.follow.pending.capacity;
        if (destination_count < 2 or destination_count > 62) return error.UnexpectedFixtureCapacity;
        while (live.queue.follow.pending.items.len < destination_count) try live.followUp("destination tail");

        try live.steer("moved plain");
        try live.queueInput(.steer, .{ .text = "moved image", .images = &.{image} });
        while (live.pending() < 64) try live.steer("moved tail");
        try t.expectError(error.QueueFull, live.followUp("outside the shared admission cap"));
        const while_running = live.inspectPendingQueue(null).?;
        try t.expectError(error.AgentBusy, live.movePendingLane(.steer, .followUp));
        try t.expect(live.inspectPendingQueue(while_running.revision) == null);
    }
    const delivery = claimed orelse return error.MissingClaimedFixture;
    const delivery_images = delivery.items[0].images.ptr;
    const before = live.inspectPendingQueue(null).?;
    const before_bytes = live.queue.bytes;
    const destination_ptr = live.queue.follow.pending.items.ptr;
    const destination_first = live.queue.follow.pending.items[0].text.ptr;
    const plain = live.queue.steering.pending.items[0].text.ptr;
    const pictured = live.queue.steering.pending.items[1];
    const moved_count = 64 - destination_count;
    try t.expectEqual(@as(usize, 64), live.pending());
    try t.expectEqual(destination_count, before.follow_up.text_only);
    try t.expectEqual(@as(usize, 1), before.steering.with_attachments);
    try t.expect(!live.state().running and !live.queue.busy());

    try t.expectError(error.SameQueueLane, live.movePendingLane(.steer, .steer));
    {
        const reset_alloc = failures.fail_index;
        const reset_resize = failures.resize_fail_index;
        failures.fail_index = failures.alloc_index;
        failures.resize_fail_index = failures.resize_index;
        defer {
            failures.fail_index = reset_alloc;
            failures.resize_fail_index = reset_resize;
        }
        try t.expectError(error.OutOfMemory, live.movePendingLane(.steer, .followUp));
    }
    try t.expect(failures.has_induced_failure);
    try t.expect(live.inspectPendingQueue(before.revision) == null);
    try t.expect(live.queue.follow.pending.items.ptr == destination_ptr);
    try t.expect(live.queue.steering.pending.items[1].images.ptr == pictured.images.ptr);
    try t.expectEqual(before_bytes, live.queue.bytes);

    try t.expectEqual(moved_count, try live.movePendingLane(.steer, .followUp));
    const after = live.inspectPendingQueue(before.revision).?;
    try t.expectEqual(before.revision + 1, after.revision);
    try t.expectEqualDeep(QueueLaneInventory{ .text_only = 0, .with_attachments = 0 }, after.steering);
    try t.expectEqualDeep(QueueLaneInventory{ .text_only = 63, .with_attachments = 1 }, after.follow_up);
    try t.expectEqual(@as(usize, 64), live.pending());
    try t.expectEqual(before_bytes, live.queue.bytes);
    const received = live.queue.follow.pending.items;
    try t.expect(received[0].text.ptr == destination_first);
    try t.expectEqualStrings("destination first", received[0].text);
    try t.expectEqualStrings("destination second", received[1].text);
    for (received[2..destination_count]) |item| try t.expectEqualStrings("destination tail", item.text);
    try t.expect(received[destination_count].text.ptr == plain);
    try t.expectEqualStrings("moved plain", received[destination_count].text);
    try t.expectEqualStrings("moved image", received[destination_count + 1].text);
    try t.expect(received[destination_count + 1].images.ptr == pictured.images.ptr);
    for (received[destination_count + 2 ..]) |item| try t.expectEqualStrings("moved tail", item.text);
    try t.expectEqualStrings("claimed fixture", delivery.items[0].text);
    try t.expect(delivery.items[0].images.ptr == delivery_images);
    try t.expectEqual(@as(usize, 1), delivery.items[0].images.len);
    try t.expectEqual(.@"one-at-a-time", live.queueMode(.steer));
    try t.expectEqual(.all, live.queueMode(.followUp));
    try t.expect(!live.queue.aborted() and !live.isRetrying());

    try t.expectEqual(@as(usize, 0), try live.movePendingLane(.steer, .followUp));
    try t.expect(live.inspectPendingQueue(after.revision) == null);
    try t.expectEqual(@as(usize, 0), mock.index);
    try t.expect(live.store.path == null);
}

test "SDK takes only the idle plaintext head and refuses to bypass an attachment or failed copy" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{
        .client = mock.client(),
        .id = "fictional-front-take",
        .allow_images = true,
    });
    defer live.deinit();
    live.setQueueMode(.steer, .@"one-at-a-time");
    live.setQueueMode(.followUp, .all);

    var claim: ?agent.inbox.Batch = null;
    defer if (claim) |batch| batch.deinit();
    {
        live.running = true;
        defer {
            live.running = false;
        }
        live.queue.begin(1);
        defer live.queue.finish();
        const image = "GIF89a0000";
        try live.queueInput(.steer, .{ .text = "claimed fixture", .images = &.{image} });
        claim = (try live.queue.pop(false)) orelse return error.MissingClaimedFixture;
        try live.steer("first editable");
        try live.queueInput(.steer, .{ .text = "picture stays first later", .images = &.{image} });
        try live.steer("later text");
        try live.followUp("other lane");
        const active = live.inspectPendingQueue(null).?;
        try t.expectError(error.AgentBusy, live.takeFrontPendingTextDraft(a, .steer));
        try t.expect(live.inspectPendingQueue(active.revision) == null);
    }

    const held = claim orelse return error.MissingClaimedFixture;
    const held_images = held.items[0].images.ptr;
    const before = live.inspectPendingQueue(null).?;
    const bytes_before = live.queue.bytes;
    const source_text = live.queue.steering.pending.items[0].text.ptr;
    const picture_images = live.queue.steering.pending.items[1].images.ptr;
    try t.expectEqualDeep(QueueLaneInventory{ .text_only = 2, .with_attachments = 1 }, before.steering);
    try t.expectEqualDeep(QueueLaneInventory{ .text_only = 1, .with_attachments = 0 }, before.follow_up);
    var failing = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    try t.expectError(error.OutOfMemory, live.takeFrontPendingTextDraft(failing.allocator(), .steer));
    try t.expect(failing.has_induced_failure);
    try t.expect(live.inspectPendingQueue(before.revision) == null);
    try t.expectEqual(bytes_before, live.queue.bytes);
    try t.expect(live.queue.steering.pending.items[0].text.ptr == source_text);

    const first = (try live.takeFrontPendingTextDraft(a, .steer)) orelse return error.MissingTextDraft;
    defer a.free(first);
    try t.expectEqualStrings("first editable", first);
    try t.expect(first.ptr != source_text);
    const after_first = live.inspectPendingQueue(before.revision).?;
    try t.expectEqual(before.revision + 1, after_first.revision);
    try t.expectEqual(bytes_before - first.len, live.queue.bytes);
    try t.expectEqualDeep(QueueLaneInventory{ .text_only = 1, .with_attachments = 1 }, after_first.steering);
    try t.expectEqualDeep(before.follow_up, after_first.follow_up);

    try t.expectError(error.PendingDraftHasAttachments, live.takeFrontPendingTextDraft(failing.allocator(), .steer));
    try t.expect(live.inspectPendingQueue(after_first.revision) == null);
    try t.expectEqual(bytes_before - first.len, live.queue.bytes);
    try t.expectEqualStrings("picture stays first later", live.queue.steering.pending.items[0].text);
    try t.expect(live.queue.steering.pending.items[0].images.ptr == picture_images);
    try t.expectEqualStrings("later text", live.queue.steering.pending.items[1].text);

    const other = (try live.takeFrontPendingTextDraft(a, .followUp)) orelse return error.MissingTextDraft;
    defer a.free(other);
    try t.expectEqualStrings("other lane", other);
    const after_other = live.inspectPendingQueue(after_first.revision).?;
    try t.expectEqual(after_first.revision + 1, after_other.revision);
    try t.expectEqualDeep(after_first.steering, after_other.steering);
    try t.expectEqual(bytes_before - first.len - other.len, live.queue.bytes);
    try t.expect(try live.takeFrontPendingTextDraft(failing.allocator(), .followUp) == null);
    try t.expect(live.inspectPendingQueue(after_other.revision) == null);
    try t.expectEqualStrings("first editable", first);
    try t.expectEqualStrings("claimed fixture", held.items[0].text);
    try t.expect(held.items[0].images.ptr == held_images);
    try t.expectEqual(.@"one-at-a-time", live.queueMode(.steer));
    try t.expectEqual(.all, live.queueMode(.followUp));
    try t.expect(!live.queue.busy() and !live.queue.aborted() and !live.isRetrying());
    try t.expectEqual(@as(usize, 0), mock.index);
    try t.expect(live.store.path == null);
}

test "SDK checked head take notifies once on commit and not on refusal or empty" {
    const t = std.testing;
    const a = t.allocator;
    const CheckedHeadNoticeTrace = struct {
        owner: *AgentSession,
        expected_revision: u64,
        notices: usize = 0,
        failure: ?anyerror = null,

        fn receive(raw: ?*anyopaque, snapshot: PendingQueueText) void {
            const trace: *@This() = @ptrCast(@alignCast(raw.?));
            trace.notices += 1;
            trace.verify(snapshot) catch |err| {
                if (trace.failure == null) trace.failure = err;
            };
        }

        fn verify(trace: *@This(), snapshot: PendingQueueText) !void {
            try t.expectEqual(@as(usize, 1), trace.notices);
            try t.expectEqual(@as(usize, 0), snapshot.steering.len);
            try t.expectEqual(@as(usize, 2), snapshot.follow_up.len);
            try t.expectEqualStrings("kept follow-up one", snapshot.follow_up[0]);
            try t.expectEqualStrings("kept follow-up two", snapshot.follow_up[1]);

            // This read locks the same Inbox and sees the committed removal.
            const inventory = trace.owner.inspectPendingQueue(null).?;
            try t.expectEqual(trace.expected_revision, inventory.revision);
            try t.expectEqual(@as(usize, 0), inventory.steering.text_only);
            try t.expectEqual(@as(usize, 2), inventory.follow_up.text_only);
        }
    };

    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var checked_head_copy: ?[]u8 = null;
    defer if (checked_head_copy) |text_copy| a.free(text_copy);
    {
        var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "checked-head-notice-fixture" });
        defer live.deinit();
        try live.queue.push(.steer, "owned checked head", false);
        try live.queue.push(.followUp, "kept follow-up one", false);
        const earlier = try live.previewPendingLane(.steer, 1);
        // A real mutation of the other lane invalidates the Inbox-wide review.
        try live.queue.push(.followUp, "kept follow-up two", false);
        const reviewed = try live.previewPendingLane(.steer, 1);
        try t.expectEqual(@as(usize, 1), reviewed.count);
        try t.expect(earlier.revision != reviewed.revision);
        const queue_before = live.inspectPendingQueue(null).?;
        const steering_mode = live.queueMode(.steer);
        const follow_mode = live.queueMode(.followUp);
        try t.expectEqual(reviewed.revision, queue_before.revision);
        var trace: CheckedHeadNoticeTrace = .{ .owner = &live, .expected_revision = reviewed.revision + 1 };
        try live.subscribePendingQueue(.{ .context = &trace, .receive = CheckedHeadNoticeTrace.receive });

        var forbidden_copy = t.FailingAllocator.init(a, .{ .fail_index = 0 });
        const no_copy_allocator = forbidden_copy.allocator();
        {
            live.running = true;
            defer live.running = false;
            try t.expectError(error.AgentBusy, live.takeFrontPendingTextDraftAtRevision(no_copy_allocator, .steer, earlier.revision));
        }
        {
            live.queue.begin(0);
            defer live.queue.finish();
            try t.expectError(error.AgentBusy, live.takeFrontPendingTextDraftAtRevision(no_copy_allocator, .steer, earlier.revision));
        }
        try t.expectError(error.StaleQueueRevision, live.takeFrontPendingTextDraftAtRevision(no_copy_allocator, .steer, earlier.revision));
        var copy_fault = t.FailingAllocator.init(a, .{ .fail_index = 0 });
        try t.expectError(error.OutOfMemory, live.takeFrontPendingTextDraftAtRevision(copy_fault.allocator(), .steer, reviewed.revision));
        try t.expect(copy_fault.has_induced_failure);
        try t.expectEqual(@as(usize, 0), trace.notices);
        try t.expectEqualDeep(queue_before, live.inspectPendingQueue(null).?);

        checked_head_copy = (try live.takeFrontPendingTextDraftAtRevision(a, .steer, reviewed.revision)) orelse return error.MissingCheckedHeadNoticeDraft;
        if (trace.failure) |err| return err;
        try t.expectEqual(@as(usize, 1), trace.notices);
        const queue_after = live.inspectPendingQueue(null).?;
        try t.expectEqual(reviewed.revision + 1, queue_after.revision);
        try t.expectEqualDeep(queue_before.follow_up, queue_after.follow_up);
        try t.expectEqual(steering_mode, live.queueMode(.steer));
        try t.expectEqual(follow_mode, live.queueMode(.followUp));

        const empty = try live.previewPendingLane(.steer, 1);
        try t.expectEqual(@as(usize, 0), empty.count);
        try t.expectEqual(queue_after.revision, empty.revision);
        try t.expect(try live.takeFrontPendingTextDraftAtRevision(no_copy_allocator, .steer, empty.revision) == null);
        try t.expect(!forbidden_copy.has_induced_failure);
        try t.expectEqual(@as(usize, 1), trace.notices);
        try t.expectEqualDeep(queue_after, live.inspectPendingQueue(null).?);
        try t.expect(try live.unsubscribePendingQueue());
        try t.expect(live.store.path == null and mock.index == 0);
    }
    try t.expectEqualStrings("owned checked head", checked_head_copy.?);
}

test "SDK queue inventory reports lane and attachment counts without taking drafts" {
    const t = std.testing;
    const Fixture = struct {
        session: *AgentSession,
        first_revision: u64,
        observed: ?QueueInventory = null,
        attempted: bool = false,
        failure: ?anyerror = null,

        fn receive(raw: ?*anyopaque, event: Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (event.kind != .user or self.attempted) return;
            self.attempted = true;
            self.record() catch |err| {
                self.failure = err;
            };
        }

        fn record(self: *@This()) !void {
            const image = "GIF89a0000";
            try self.session.steer("plain steering");
            try self.session.queueInput(.steer, .{ .text = "captioned image", .images = &.{image} });
            try self.session.followUp("plain follow-up");
            try self.session.queueInput(.followUp, .{ .images = &.{image} });
            const full = self.session.inspectPendingQueue(self.first_revision) orelse return error.ExpectedQueueInventory;
            try t.expectEqual(self.first_revision + 4, full.revision);
            try t.expectEqual(@as(usize, 1), full.steering.text_only);
            try t.expectEqual(@as(usize, 1), full.steering.with_attachments);
            try t.expectEqual(@as(usize, 1), full.follow_up.text_only);
            try t.expectEqual(@as(usize, 1), full.follow_up.with_attachments);
            try t.expectEqual(@as(usize, 4), self.session.pending());
            try t.expectError(error.AgentBusy, self.session.clearQueue());
            try t.expect(self.session.inspectPendingQueue(full.revision) == null);
            self.observed = full;
        }
    };

    const responses =
        \\[{"content":"current","expect":{"last_images":0,"last_contains":"active request"}},
        \\ {"content":"steering text","expect":{"last_images":0,"last_contains":"plain steering"}},
        \\ {"content":"steering image","expect":{"last_images":1,"last_contains":"captioned image"}},
        \\ {"content":"follow-up text","expect":{"last_images":0,"last_contains":"plain follow-up"}},
        \\ {"content":"follow-up image","expect":{"last_images":1}}]
    ;
    var mock = try ai.mock.MockModel.loadFromJson(t.allocator, responses);
    defer mock.deinit(t.allocator);
    var session = try createAgentSession(t.allocator, t.io, .{ .client = mock.client(), .allow_images = true, .stream = false });
    defer session.deinit();

    try t.expectError(error.TurnAlreadyFinished, session.steer("too early"));
    const initial = session.inspectPendingQueue(null) orelse return error.ExpectedQueueInventory;
    try t.expectEqual(@as(u64, 0), initial.revision);
    try t.expectEqual(@as(usize, 0), initial.steering.text_only + initial.steering.with_attachments);
    try t.expectEqual(@as(usize, 0), initial.follow_up.text_only + initial.follow_up.with_attachments);
    try t.expect(session.inspectPendingQueue(initial.revision) == null);

    var fixture: Fixture = .{ .session = &session, .first_revision = initial.revision };
    var reply = try session.prompt("active request", .{ .context = &fixture, .receive = Fixture.receive });
    defer reply.deinit(t.allocator);
    if (fixture.failure) |err| return err;
    const full = fixture.observed orelse return error.ExpectedQueueInventory;
    const drained = session.inspectPendingQueue(full.revision) orelse return error.ExpectedQueueInventory;
    try t.expect(drained.revision > full.revision);
    try t.expectEqual(@as(usize, 0), drained.steering.text_only + drained.steering.with_attachments);
    try t.expectEqual(@as(usize, 0), drained.follow_up.text_only + drained.follow_up.with_attachments);
    try t.expectEqual(@as(usize, 5), mock.index);
    try t.expectEqualStrings("follow-up image", reply.final_text);
    try t.expect(session.inspectPendingQueue(drained.revision) == null);

    const saturated: u64 = std.math.maxInt(u64);
    session.queue.mu.lockUncancelable(session.io);
    session.queue.revision = saturated;
    session.queue.mu.unlock(session.io);
    const still_reported = session.inspectPendingQueue(saturated) orelse return error.ExpectedQueueInventory;
    try t.expectEqual(saturated, still_reported.revision);
}

test "SDK pending lane kinds explain the idle attachment-head refusal without taking drafts" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{
        .client = mock.client(),
        .id = "pending-kind-fixture",
        .allow_images = true,
    });
    defer live.deinit();
    try t.expectEqual(@as(usize, 0), (try live.previewPendingLane(.followUp, 1)).count);
    try t.expectError(error.InvalidQueuePreviewLimit, live.previewPendingLane(.steer, 0));

    const image = "GIF89a0000";
    const while_running = blk: {
        live.running = true;
        defer live.running = false;
        live.queue.begin(0);
        defer live.queue.finish();
        try live.steer("editable fixture");
        try live.queueInput(.followUp, .{ .text = "other caption", .images = &.{image} });
        try live.queueInput(.steer, .{ .images = &.{image} });
        try live.steer("later fixture");
        const inventory = live.inspectPendingQueue(null).?;
        const inspected = try live.previewPendingLane(.steer, 2);
        try t.expectEqual(inventory.revision, inspected.revision);
        try t.expectEqual(@as(usize, 2), inspected.count);
        try t.expectEqual(@as(?QueueDraftKind, .text_only), inspected.kinds[0]);
        try t.expectEqual(@as(?QueueDraftKind, .attachment_only), inspected.kinds[1]);
        try t.expect(inspected.has_more and inspected.kinds[2] == null);
        try t.expectError(error.AgentBusy, live.takeFrontPendingTextDraft(a, .steer));
        try t.expect(live.inspectPendingQueue(inventory.revision) == null);
        break :blk inspected;
    };
    const first_text = (try live.takeFrontPendingTextDraft(a, .steer)) orelse return error.MissingQueueFixtureText;
    defer a.free(first_text);
    try t.expectEqualStrings("editable fixture", first_text);

    const head = try live.previewPendingLane(.steer, QueueLanePreview.maximum_items);
    try t.expectEqual(while_running.revision + 1, head.revision);
    try t.expectEqual(@as(usize, 2), head.count);
    try t.expect(!head.has_more);
    try t.expectEqual(@as(?QueueDraftKind, .attachment_only), head.kinds[0]);
    try t.expectEqual(@as(?QueueDraftKind, .text_only), head.kinds[1]);
    const before_refusal = live.inspectPendingQueue(null).?;
    try t.expectError(error.PendingDraftHasAttachments, live.takeFrontPendingTextDraft(a, .steer));
    try t.expectEqualDeep(head, try live.previewPendingLane(.steer, QueueLanePreview.maximum_items));
    try t.expect(live.inspectPendingQueue(before_refusal.revision) == null);

    const other = try live.previewPendingLane(.followUp, 1);
    try t.expectEqual(@as(usize, 1), other.count);
    try t.expect(!other.has_more);
    try t.expectEqual(@as(?QueueDraftKind, .text_with_attachments), other.kinds[0]);
    try t.expectEqual(@as(?QueueDraftKind, .text_only), while_running.kinds[0]);
    try t.expect(live.store.path == null and mock.index == 0);
}

test "SDK reviewed pending text take rejects stale and busy heads and returns independently owned text" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    const copy = blk: {
        var live = try createAgentSession(a, t.io, .{
            .client = mock.client(),
            .id = "reviewed-head-fixture",
            .allow_images = true,
        });
        defer live.deinit();
        var forbidden = t.FailingAllocator.init(a, .{ .fail_index = 0 });
        const no_copy = forbidden.allocator();
        const empty = try live.previewPendingLane(.steer, 1);
        try t.expect(try live.takeFrontPendingTextDraftAtRevision(no_copy, .steer, empty.revision) == null);
        {
            live.queue.begin(0);
            defer live.queue.finish();
            try live.steer("first reviewed head");
            try live.followUp("unchanged other lane");
        }
        const reviewed = try live.previewPendingLane(.steer, 1);
        const old_head = (try live.takeFrontPendingTextDraft(a, .steer)) orelse return error.MissingOldReviewedHead;
        defer a.free(old_head);
        try t.expectEqualStrings("first reviewed head", old_head);
        {
            live.queue.begin(0);
            defer live.queue.finish();
            try live.steer("owned replacement head");
            try t.expect(!live.running and live.queue.busy());
            try t.expectError(error.AgentBusy, live.takeFrontPendingTextDraftAtRevision(no_copy, .steer, reviewed.revision));
        }
        const replacement = try live.previewPendingLane(.steer, 1);
        try t.expectEqualDeep(reviewed.kinds, replacement.kinds);
        try t.expectEqual(reviewed.count, replacement.count);
        try t.expectEqual(reviewed.revision + 2, replacement.revision);
        {
            live.running = true;
            defer live.running = false;
            try t.expect(!live.queue.busy());
            try t.expectError(error.AgentBusy, live.takeFrontPendingTextDraftAtRevision(no_copy, .steer, reviewed.revision));
            try t.expectError(error.AgentBusy, live.takeFrontPendingTextDraftAtRevision(no_copy, .steer, replacement.revision));
        }
        try t.expectError(error.StaleQueueRevision, live.takeFrontPendingTextDraftAtRevision(no_copy, .steer, reviewed.revision));
        try t.expect(!forbidden.has_induced_failure);

        const before = live.inspectPendingQueue(null).?;
        var failing = t.FailingAllocator.init(a, .{ .fail_index = 0 });
        try t.expectError(error.OutOfMemory, live.takeFrontPendingTextDraftAtRevision(failing.allocator(), .steer, replacement.revision));
        try t.expect(failing.has_induced_failure);
        try t.expectEqualDeep(before, live.inspectPendingQueue(null).?);
        const owned = (try live.takeFrontPendingTextDraftAtRevision(a, .steer, replacement.revision)) orelse return error.MissingReplacementHead;
        errdefer a.free(owned);
        try t.expectEqualStrings("owned replacement head", owned);
        const drained = try live.previewPendingLane(.steer, 1);
        try t.expectEqual(replacement.revision + 1, drained.revision);
        try t.expectEqual(@as(usize, 0), drained.count);
        try t.expect(try live.takeFrontPendingTextDraftAtRevision(no_copy, .steer, drained.revision) == null);

        {
            live.queue.begin(0);
            defer live.queue.finish();
            try live.queueInput(.steer, .{ .images = &.{"GIF89a0000"} });
            try live.steer("not skipped");
        }
        const attached = try live.previewPendingLane(.steer, 2);
        try t.expectEqual(@as(?QueueDraftKind, .attachment_only), attached.kinds[0]);
        try t.expectEqual(@as(?QueueDraftKind, .text_only), attached.kinds[1]);
        try t.expectError(error.PendingDraftHasAttachments, live.takeFrontPendingTextDraftAtRevision(no_copy, .steer, attached.revision));
        try t.expectEqualDeep(attached, try live.previewPendingLane(.steer, 2));
        try t.expect(!forbidden.has_induced_failure);
        var remaining = try live.getQueue(a);
        defer remaining.deinit();
        try t.expectEqual(@as(usize, 1), remaining.follow_up.len);
        try t.expectEqualStrings("unchanged other lane", remaining.follow_up[0]);
        try t.expect(live.store.path == null and mock.index == 0);
        break :blk owned;
    };
    defer a.free(copy);
    try t.expectEqualStrings("owned replacement head", copy);
    try t.expectEqual(@as(usize, 0), mock.index);
}

test "SDK uses copied tier rates and reports opt-in retry facts" {
    const Fixture = struct {
        started: bool = false,
        done: bool = false,
        fn receive(raw: ?*anyopaque, e: Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (e.kind == .auto_retry_start) self.started = e.attempt == 1 and e.max_attempts == 1 and e.delay_ms == 10;
            if (e.kind == .auto_retry_end) self.done = self.started and e.attempt == 1 and !e.is_error;
        }
    };
    const t = std.testing;
    var mock = try ai.mock.MockModel.loadFromJson(t.allocator,
        \\[{"failure":"rate_limit"},{"content":"ok","usage":{"input":100,"output":5}}]
    );
    defer mock.deinit(t.allocator);
    try t.expectError(error.InvalidModelCost, createAgentSession(t.allocator, t.io, .{ .client = mock.client(), .cost = .{ .input = -1, .output = 1 } }));
    try t.expectError(error.InvalidRetryPolicy, createAgentSession(t.allocator, t.io, .{ .client = mock.client(), .retry = .{ .max_retries = 10 } }));
    var tiers = [_]ai.pricing.Tier{.{ .inputTokensAbove = 99, .input = 2, .output = 4 }};
    var s = try createAgentSession(t.allocator, t.io, .{
        .client = mock.client(),
        .cost = .{ .input = 1, .output = 1, .tiers = &tiers },
        .retry = .{ .enabled = true, .max_retries = 1, .base_delay_ms = 10 },
    });
    defer s.deinit();
    tiers[0].input = 99;
    var state: Fixture = .{};
    var result = try s.prompt("hi", .{ .context = &state, .receive = Fixture.receive });
    defer result.deinit(t.allocator);
    try t.expect(state.done);
    try t.expectEqual(2, result.turns);
    var history = try s.getMessages(t.allocator);
    defer history.deinit();
    const cost = history.entries[1].usage.?.cost.?;
    try t.expect(cost.estimateSource.? == .local);
    try t.expectApproxEqAbs(@as(f64, 0.00022), cost.total, 1e-10);
}

test "SDK retains declared image estimates through owned reopen and replacement" {
    const t = std.testing;
    const a = t.allocator;
    const Fixture = struct {
        calls: usize = 0,

        fn client(self: *@This()) ai.ModelClient {
            return .{ .ptr = self, .completeFn = complete };
        }

        fn complete(ptr: *anyopaque, gpa: Allocator, _: []const ai.ChatMessage, _: []const u8) anyerror!ai.ModelResponse {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.calls += 1;
            const content = try gpa.dupe(u8, "fictional receipt");
            errdefer gpa.free(content);
            return .{
                .content = content,
                .tool_calls = try gpa.alloc(ai.ToolCall, 0),
                .usage = .{ .input = 8, .output = 10, .imageOutput = 4, .reasoning = 3, .totalTokens = 18 },
                .image_output_split = .{ .non_image_tokens = 6, .image_tokens = 4 },
            };
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(t.io, &buf)];
    const id = "image-price-sdk-fixture";
    var writer = Fixture{};
    const raw = captured: {
        var first = try createAgentSession(a, t.io, .{
            .client = writer.client(),
            .directory = dir,
            .cwd = dir,
            .id = id,
            .provider = "fixture",
            .api = "mock",
            .model = "priced",
            .stream = false,
            .cost = .{ .input = 2, .output = 3 },
            .image_output_rate = .{ .usd_per_million_tokens = 7 },
        });
        defer first.deinit();
        var reply = try first.prompt("write a fictional receipt", null);
        defer reply.deinit(a);
        try t.expectEqual(@as(usize, 1), writer.calls);
        const leaf = std.fs.path.basename(first.state().session_file.?);
        break :captured try tmp.dir.readFileAlloc(t.io, leaf, a, .limited(64 * 1024));
    };
    defer a.free(raw);
    try t.expect(std.mem.indexOf(u8, raw, "\"image_output_split\"") == null);
    try t.expect(std.mem.indexOf(u8, raw, "\"image_output_rate\"") == null);
    try t.expect(std.mem.indexOf(u8, raw, "\"imageOutput\":4") != null);

    var reader = Fixture{};
    var reopened = try createAgentSession(a, t.io, .{
        .client = reader.client(),
        .directory = dir,
        .cwd = dir,
        .id = id,
        .provider = "fixture",
        .api = "mock",
        .model = "priced",
        .stream = false,
        .cost = .{ .input = 101, .output = 103 },
        .image_output_rate = .{ .usd_per_million_tokens = 107 },
    });
    defer reopened.deinit();
    var history = try reopened.getMessages(a);
    defer history.deinit();
    try t.expectEqual(@as(usize, 2), history.entries.len);
    const old = history.entries[1].usage.?.cost.?;
    try t.expectApproxEqAbs(@as(f64, 46e-6), old.output, 1e-12);
    try t.expectApproxEqAbs(@as(f64, 62e-6), old.total, 1e-12);
    try t.expectEqual(.local, old.estimateSource.?);
    try t.expect(!old.totalFromProvider);
    const evidence = try reopened.usageEvidence();
    try t.expectEqual(@as(usize, 1), evidence.eligible_entries);
    try t.expectEqual(@as(?u64, 4), evidence.image_output.subtotal.tokens);
    try t.expectEqual(@as(?u64, 10), evidence.output.subtotal.tokens);
    try t.expectEqual(@as(usize, 0), reader.calls);
    const raw_after_read = try tmp.dir.readFileAlloc(t.io, std.fs.path.basename(reopened.state().session_file.?), a, .limited(64 * 1024));
    defer a.free(raw_after_read);
    try t.expectEqualStrings(raw, raw_after_read);

    var exact: Model = .{
        .client = reader.client(),
        .provider = "fixture",
        .api = "mock",
        .model = "replacement",
        .cost = .{ .input = 3, .output = 5 },
        .image_output_rate = .{ .usd_per_million_tokens = 11 },
    };
    try reopened.setModel(exact);
    exact.image_output_rate = null;
    try t.expectEqual(@as(usize, 0), reader.calls);
    var priced = try reopened.prompt("different declared rates", null);
    defer priced.deinit(a);

    exact.model = "unpriced";
    try reopened.setModel(exact);
    var unpriced = try reopened.prompt("no image rate", null);
    defer unpriced.deinit(a);
    var all = try reopened.getMessages(a);
    defer all.deinit();
    try t.expectEqual(@as(usize, 6), all.entries.len);
    try t.expectEqualDeep(old, all.entries[1].usage.?.cost.?);
    try t.expectApproxEqAbs(@as(f64, 98e-6), all.entries[3].usage.?.cost.?.total, 1e-12);
    try t.expect(all.entries[5].usage.?.cost == null);
    try t.expectEqual(@as(usize, 2), reader.calls);
}

test "SDK exhausts both retry caps in order without waiting and recovers on the same owner" {
    const RetryExhaustionWitness = struct {
        const checks = std.testing;
        const Cause = enum { rate_limited, unavailable, unexpected };
        const Notice = struct {
            kind: agent.EventKind,
            ordinal: usize,
            maximum: usize,
            delay_ms: usize,
            failed: bool,
            retrying: bool,
            cause: Cause,
            calls: usize,
        };
        const Config = struct {
            id: []const u8,
            max_turns: usize,
            failures: []const anyerror,
            notices: []const Notice,
            exhausted: anyerror,
        };
        const exhausting = "exhaust retry fixture";
        const fresh = "fresh retry fixture prompt";
        const answer = "fresh retry fixture answer";
        // Every sampled deadline is 10, 20 or 25 ms from its first tick.
        // Its next awake sample is 100 ms later; Inbox never waits on it.
        const clock_step: i96 = 100 * std.time.ns_per_ms;
        threadlocal var clock_owner: ?*@This() = null;

        parent_io: Io,
        failures: []const anyerror,
        owner: ?*AgentSession = null,
        calls: usize = 0,
        awake_nanoseconds: i96 = 0,
        backoff_samples: usize = 0,
        actual: [6]Notice = undefined,
        observed: usize = 0,
        overflow: bool = false,
        assistants: usize = 0,
        deltas: usize = 0,
        completions: usize = 0,
        turn_limits: usize = 0,

        fn now(userdata: ?*anyopaque, clock: Io.Clock) Io.Timestamp {
            const self = clock_owner orelse @panic("unbound SDK retry fixture clock");
            std.debug.assert(userdata == self.parent_io.userdata);
            if (clock != .awake) return self.parent_io.vtable.now(userdata, clock);
            self.awake_nanoseconds += clock_step;
            if (self.owner) |active| {
                if (active.isRetrying()) self.backoff_samples += 1;
            }
            return .{ .nanoseconds = self.awake_nanoseconds };
        }

        fn complete(raw: *anyopaque, allocator: Allocator, messages: []const ai.ChatMessage, _: []const u8) anyerror!ai.ModelResponse {
            const self: *@This() = @ptrCast(@alignCast(raw));
            const call_index = self.calls;
            self.calls += 1;
            if (messages.len == 0 or call_index > self.failures.len) return error.UnexpectedRetryExhaustionRequest;
            try checks.expect(!self.owner.?.isRetrying());
            const input = messages[messages.len - 1];
            try checks.expect(std.mem.eql(u8, input.role, "user"));
            const pending_failure = call_index < self.failures.len;
            try checks.expect(std.mem.eql(u8, input.content, if (pending_failure) exhausting else fresh));
            if (pending_failure) return self.failures[call_index];
            const content = try allocator.dupe(u8, answer);
            errdefer allocator.free(content);
            return .{ .content = content, .tool_calls = try allocator.alloc(ai.ToolCall, 0) };
        }

        fn receive(raw: ?*anyopaque, event: Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            switch (event.kind) {
                .auto_retry_start, .auto_retry_end => {
                    if (self.observed == self.actual.len) {
                        self.overflow = true;
                        return;
                    }
                    const cause: Cause = if (std.mem.eql(u8, event.text, @errorName(error.ProviderRateLimited)))
                        .rate_limited
                    else if (std.mem.eql(u8, event.text, @errorName(error.ProviderUnavailable)))
                        .unavailable
                    else
                        .unexpected;
                    self.actual[self.observed] = .{
                        .kind = event.kind,
                        .ordinal = event.attempt,
                        .maximum = event.max_attempts,
                        .delay_ms = event.delay_ms,
                        .failed = event.is_error,
                        .retrying = self.owner.?.isRetrying(),
                        .cause = cause,
                        .calls = self.calls,
                    };
                    self.observed += 1;
                },
                .assistant => self.assistants += 1,
                .text_delta => self.deltas += 1,
                .done => self.completions += 1,
                .turn_limit => self.turn_limits += 1,
                else => {},
            }
        }

        fn start(ordinal: usize, maximum: usize, delay_ms: usize, cause: Cause, calls: usize) Notice {
            return .{
                .kind = .auto_retry_start,
                .ordinal = ordinal,
                .maximum = maximum,
                .delay_ms = delay_ms,
                .failed = false,
                .retrying = true,
                .cause = cause,
                .calls = calls,
            };
        }

        fn finish(ordinal: usize, cause: Cause, calls: usize) Notice {
            return .{
                .kind = .auto_retry_end,
                .ordinal = ordinal,
                .maximum = 0,
                .delay_ms = 0,
                .failed = true,
                .retrying = false,
                .cause = cause,
                .calls = calls,
            };
        }

        fn expectNoAnswer(owner: *AgentSession, allocator: Allocator) !void {
            const absent = try owner.getLastAssistantText(allocator);
            defer if (absent) |unexpected| allocator.free(unexpected);
            try checks.expect(absent == null);
        }

        fn exercise(cfg: Config) !void {
            const allocator = checks.allocator;
            var fixture: @This() = .{ .parent_io = checks.io, .failures = cfg.failures };
            var vtable = fixture.parent_io.vtable.*;
            vtable.now = now;
            const scoped_io: Io = .{ .userdata = fixture.parent_io.userdata, .vtable = &vtable };
            try checks.expect(clock_owner == null);
            clock_owner = &fixture;
            defer clock_owner = null;

            var live = try createAgentSession(allocator, scoped_io, .{
                .client = .{ .ptr = &fixture, .completeFn = complete },
                .id = cfg.id,
                .stream = false,
                .max_turns = cfg.max_turns,
                .retry = .{ .enabled = true, .max_retries = 3, .base_delay_ms = 10, .max_agent_delay_ms = 25 },
            });
            defer live.deinit();
            fixture.owner = &live;
            const listener: Listener = .{ .context = &fixture, .receive = receive };
            try checks.expect(live.autoRetryEnabled() and !live.isRetrying());
            try checks.expectError(cfg.exhausted, live.prompt(exhausting, listener));
            try checks.expect(!fixture.overflow);
            try checks.expectEqual(cfg.notices.len, fixture.observed);
            for (cfg.notices, fixture.actual[0..fixture.observed]) |wanted, got_notice| try checks.expectEqualDeep(wanted, got_notice);
            const attempted = cfg.notices[cfg.notices.len - 1].calls;
            try checks.expectEqual(attempted, fixture.calls);
            try checks.expectEqual(2 * (cfg.notices.len - 1), fixture.backoff_samples);
            try checks.expectEqual(@as(usize, 0), fixture.assistants + fixture.deltas + fixture.completions + fixture.turn_limits);
            try checks.expect(!live.state().running and !live.isRetrying() and !live.abortRetry());
            try expectNoAnswer(&live, allocator);

            const backoff_before_fresh = fixture.backoff_samples;
            var recovered = try live.prompt(fresh, listener);
            defer recovered.deinit(allocator);
            try checks.expectEqual(@as(usize, 1), recovered.turns);
            try checks.expect(!recovered.hit_turn_limit);
            try checks.expectEqualStrings(answer, recovered.final_text);
            try checks.expectEqual(attempted + 1, fixture.calls);
            try checks.expectEqual(cfg.notices.len, fixture.observed);
            try checks.expectEqual(backoff_before_fresh, fixture.backoff_samples);
            try checks.expectEqual(@as(usize, 1), fixture.assistants);
            try checks.expectEqual(@as(usize, 1), fixture.completions);
            try checks.expectEqual(@as(usize, 0), fixture.turn_limits);
            try checks.expect(live.autoRetryEnabled() and !live.isRetrying() and live.pending() == 0 and live.store.path == null);
            const owned_answer = (try live.getLastAssistantText(allocator)) orelse return error.MissingRetryRecoveryAnswer;
            defer allocator.free(owned_answer);
            try checks.expectEqualStrings(answer, owned_answer);
        }
    };
    const Fixture = RetryExhaustionWitness;
    try Fixture.exercise(.{
        .id = "fictional-retry-policy-cap",
        .max_turns = 8,
        .exhausted = error.ProviderUnavailable,
        .failures = &.{ error.ProviderRateLimited, error.ProviderUnavailable, error.ProviderRateLimited, error.ProviderUnavailable },
        .notices = &.{
            Fixture.start(1, 3, 10, .rate_limited, 1),
            Fixture.start(2, 3, 20, .unavailable, 2),
            Fixture.start(3, 3, 25, .rate_limited, 3),
            Fixture.finish(3, .unavailable, 4),
        },
    });
    try Fixture.exercise(.{
        .id = "fictional-retry-turn-cap",
        .max_turns = 3,
        .exhausted = error.ProviderRateLimited,
        .failures = &.{ error.ProviderRateLimited, error.ProviderUnavailable, error.ProviderRateLimited },
        .notices = &.{
            Fixture.start(1, 2, 10, .rate_limited, 1),
            Fixture.start(2, 2, 20, .unavailable, 2),
            Fixture.finish(2, .rate_limited, 3),
        },
    });
}

test "SDK image pricing rejects incomplete replacements without reusing response splits" {
    const t = std.testing;
    const a = t.allocator;
    const Fixture = struct {
        calls: usize = 0,

        fn client(self: *@This()) ai.ModelClient {
            return .{ .ptr = self, .completeFn = complete };
        }

        fn complete(ptr: *anyopaque, gpa: Allocator, _: []const ai.ChatMessage, _: []const u8) anyerror!ai.ModelResponse {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            const split: ?ImageOutputSplit = switch (self.calls) {
                0, 4, 5 => .{ .non_image_tokens = 6, .image_tokens = 4 },
                1 => null,
                2 => .{ .non_image_tokens = 7, .image_tokens = 3 },
                3 => .{ .non_image_tokens = 5, .image_tokens = 4 },
                else => return error.UnexpectedRequest,
            };
            self.calls += 1;
            const content = try gpa.dupe(u8, "fictional response");
            errdefer gpa.free(content);
            return .{
                .content = content,
                .tool_calls = try gpa.alloc(ai.ToolCall, 0),
                .usage = .{ .input = 8, .output = 10, .imageOutput = 4, .reasoning = 3, .totalTokens = 18 },
                .image_output_split = split,
            };
        }
    };
    var active = Fixture{};
    var not_admitted = Fixture{};
    const rate: ImageOutputRate = .{ .usd_per_million_tokens = 7 };
    try t.expectError(error.InvalidModelCost, createAgentSession(a, t.io, .{
        .client = not_admitted.client(),
        .image_output_rate = rate,
    }));

    var session = try createAgentSession(a, t.io, .{
        .client = active.client(),
        .provider = "fixture",
        .api = "mock",
        .model = "priced",
        .stream = false,
        .cost = .{ .input = 2, .output = 3 },
        .image_output_rate = rate,
    });
    defer session.deinit();
    var first = try session.prompt("initial typed split", null);
    defer first.deinit(a);
    var before = try session.getMessages(a);
    defer before.deinit();
    const original = before.entries[1].usage.?.cost.?;
    try t.expectApproxEqAbs(@as(f64, 46e-6), original.output, 1e-12);
    try t.expectApproxEqAbs(@as(f64, 62e-6), original.total, 1e-12);
    try t.expectEqual(.local, original.estimateSource.?);

    const scoped: Model = .{ .client = active.client(), .provider = "fixture", .api = "mock", .model = "scoped" };
    try session.setScopedModels(&.{scoped});
    var invalid: Model = .{
        .client = not_admitted.client(),
        .provider = "fixture",
        .api = "mock",
        .model = "would-replace",
        .image_output_rate = .{ .usd_per_million_tokens = 99 },
    };
    try t.expectError(error.InvalidModelCost, session.setScopedModels(&.{invalid}));
    try t.expectEqual(@as(usize, 1), session.getScopedModels().len);
    try t.expectEqualStrings("scoped", session.getScopedModels()[0].model);
    try t.expectError(error.InvalidModelCost, session.setModel(invalid));
    invalid.cost = .{ .input = 101, .output = 103 };
    invalid.image_output_rate = .{ .usd_per_million_tokens = -1 };
    try t.expectError(error.InvalidModelCost, session.setModel(invalid));
    try t.expectEqualStrings("priced", session.currentModel().?.model);
    try t.expectEqual(@as(usize, 1), active.calls);
    try t.expectEqual(@as(usize, 0), not_admitted.calls);

    for ([_][]const u8{ "split absent", "image count mismatch", "whole output mismatch", "fresh complete split" }) |prompt_text| {
        var reply = try session.prompt(prompt_text, null);
        defer reply.deinit(a);
    }
    const selected = (try session.cycleModel(.next)).?;
    try t.expectEqualStrings("scoped", selected.model);
    var unpriced = try session.prompt("explicitly unpriced replacement", null);
    defer unpriced.deinit(a);

    var all = try session.getMessages(a);
    defer all.deinit();
    try t.expectEqual(@as(usize, 12), all.entries.len);
    try t.expectEqualDeep(original, all.entries[1].usage.?.cost.?);
    for ([_]usize{ 3, 5, 7, 11 }) |index| {
        try t.expectEqual(@as(?u64, 4), all.entries[index].usage.?.imageOutput);
        try t.expect(all.entries[index].usage.?.cost == null);
    }
    try t.expectEqualStrings("priced", all.entries[9].model.?);
    try t.expectEqualDeep(original, all.entries[9].usage.?.cost.?);
    try t.expectEqualStrings("scoped", all.entries[11].model.?);
    try t.expectEqual(@as(usize, 6), active.calls);
    try t.expectEqual(@as(usize, 0), not_admitted.calls);
}

test "model changes are atomic, retain history, scope private replay and never widen grants" {
    const a = std.testing.allocator;
    var first = try ai.mock.MockModel.loadFromJson(a,
        \\[{"expect":{"tools":["ls","read"],"streaming":true},"content":"before","usage":{"input":55,"output":5}},
        \\ {"expect":{"tools":["ls"],"continuations":1},"content":"original","usage":{"input":70,"output":6}}]
    );
    defer first.deinit(a);
    var second = try ai.mock.MockModel.loadFromJson(a,
        \\[{"expect":{"tools":[],"streaming":false,"message_count":6,"continuations":0,"system_contains":"keep me"},
        \\  "content":"after","usage":{"input":80,"output":7}},
        \\ {"expect":{"tools":["read"],"streaming":true,"continuations":0},"chunks":["a","b"],"usage":{"input":90,"output":1}}]
    );
    defer second.deinit(a);
    var session = try createAgentSession(a, std.testing.io, .{
        .client = first.client(),
        .provider = "first",
        .api = "mock",
        .model = "same",
        .tools = &.{ .ls, .read, .ls },
        .system = "keep me",
        .compaction = .{ .context_window = 6000, .model_window = 8000 },
        .cost = .{ .input = 1, .output = 2 },
    });
    defer session.deinit();
    var one = try session.prompt("hello", null);
    defer one.deinit(a);
    session.store.session.entries.items[1].continuation = try a.dupe(u8, "private");
    try session.setActiveTools(&.{.ls});
    try std.testing.expectError(error.ToolNotGranted, session.setActiveTools(&.{ .read, .grep }));
    try std.testing.expect(session.getActiveTools().contains(.ls));
    try std.testing.expectEqual(1, session.getActiveTools().count());

    var name = "second".*;
    var tiers = [_]ai.pricing.Tier{.{ .inputTokensAbove = 75, .input = 10, .output = 20 }};
    var replacement = Model{ .client = second.client(), .provider = &name, .api = "mock", .model = "same", .model_window = 3000, .supports_images = true };
    replacement.api = "";
    try std.testing.expectError(error.InvalidModelIdentity, session.setModel(replacement));
    replacement.api = "mock";
    replacement.model_window = 0;
    try std.testing.expectError(error.InvalidContextWindow, session.setModel(replacement));
    replacement.model_window = 3000;
    replacement.cost = .{ .input = -1, .output = 0 };
    try std.testing.expectError(error.InvalidModelCost, session.setModel(replacement));
    try std.testing.expectEqual(6000, (try session.contextUsage()).contextWindow.?);
    var two = try session.prompt("still here", null);
    defer two.deinit(a);
    try std.testing.expectEqual(76, (try session.contextUsage()).tokens);
    try std.testing.expectEqual(0, second.index);

    replacement.cost = .{ .input = 4, .output = 8, .tiers = &tiers };
    try session.setModel(replacement);
    tiers[0].input = -1;
    name[0] = 'x';
    try std.testing.expectEqual(3000, (try session.contextUsage()).contextWindow.?);
    try std.testing.expect((try session.contextUsage()).lastUsageTokens == null);
    try std.testing.expectError(error.ImagesBlocked, session.promptInput(.{ .images = &.{"bytes"} }, null));
    try session.setActiveTools(&.{});
    try session.setStreaming(false);
    try session.setAutoCompaction(true);
    var three = try session.prompt("next", null);
    defer three.deinit(a);
    try std.testing.expectEqualStrings("after", three.final_text);
    try session.setModel(.{ .client = second.client(), .provider = "second", .model = "other", .api = "mock" });
    try std.testing.expectEqual(6000, (try session.contextUsage()).contextWindow.?);
    try session.setActiveTools(&.{.read});
    try session.setStreaming(true);
    var four = try session.prompt("finish", null);
    defer four.deinit(a);
    try std.testing.expectEqualStrings("ab", four.final_text);
    var messages = try session.getMessages(a);
    defer messages.deinit();
    try std.testing.expectEqual(8, messages.entries.len);
    try std.testing.expectEqualStrings("first", messages.entries[1].provider.?);
    try std.testing.expectEqualStrings("second", messages.entries[5].provider.?);
    try std.testing.expectEqualStrings("other", messages.entries[7].model.?);
    try std.testing.expectApproxEqAbs(@as(f64, 65e-6), messages.entries[1].usage.?.cost.?.total, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 940e-6), messages.entries[5].usage.?.cost.?.total, 1e-12);
    try std.testing.expect(messages.entries[7].usage.?.cost == null);
}

test "SDK strict live archive owns only the current original branch and ordinary metadata" {
    const t = std.testing;
    const a = t.allocator;
    const fallback_ms: i64 = 1709164801234;
    const answer_ms: i64 = 1709164800012;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);

    const exported = owned: {
        var live = try createAgentSession(a, t.io, .{
            .client = mock.client(),
            .id = "strict-live-owned",
            .cwd = "fictional-owned-project",
        });
        defer live.deinit();
        const tree = &live.store.session;
        try tree.setName("selected fixture title");
        const root = try tree.appendMessage(null, "user", "ordinary selected root", null, null);
        try tree.setLabel(root, "selected bookmark", null);
        const selected = try tree.append(.{
            .id = "",
            .parent_id = root,
            .role = "assistant",
            .content = "ordinary selected answer",
            .timestamp_ms = answer_ms,
            .continuation = "excluded private continuation fixture",
        });
        const sibling = try tree.appendMessage(root, "assistant", "inactive sibling content", null, null);
        _ = try tree.append(.{ .id = "", .parent_id = sibling, .kind = .replay, .role = "user", .content = "inactive projected fixture" });
        try tree.setTip(selected);
        tree.dirty = false;

        const checkpoint = try live.checkpointActiveHistory();
        const next_seq = tree.next_seq;
        const bytes = try live.exportUnprojectedActiveBranchJsonl(a, checkpoint, fallback_ms);
        errdefer a.free(bytes);
        try t.expectEqualDeep(checkpoint, try live.checkpointActiveHistory());
        try t.expectEqualStrings(selected, tree.lastEntryId().?);
        try t.expectEqual(next_seq, tree.next_seq);
        try t.expect(!tree.dirty and live.store.path == null and mock.index == 0);
        break :owned bytes;
    };
    defer a.free(exported);

    const eol = std.mem.indexOfScalar(u8, exported, '\n') orelse return error.MissingArchiveFixtureHeader;
    const header = try std.json.parseFromSlice(std.json.Value, a, exported[0..eol], .{});
    defer header.deinit();
    try t.expect(header.value == .object);
    const timestamp = header.value.object.get("timestamp") orelse return error.MissingArchiveFixtureTimestamp;
    try t.expect(timestamp == .string);
    const supplied = try agent.session.iso(a, fallback_ms);
    defer a.free(supplied);
    try t.expectEqualStrings(supplied, timestamp.string);

    var restored = try agent.Session.parseJsonl(a, exported);
    defer restored.deinit();
    try t.expect(restored.foreign_source);
    try t.expectEqualStrings("strict-live-owned", restored.id);
    try t.expectEqualStrings("fictional-owned-project", restored.cwd);
    try t.expectEqualStrings("selected fixture title", restored.name);
    try t.expectEqual(@as(usize, 2), restored.entries.items.len);
    try t.expectEqualStrings("m2", restored.lastEntryId().?);
    const root = restored.entry("m1").?;
    const answer = restored.entry("m2").?;
    try t.expectEqualStrings("ordinary selected root", root.content);
    try t.expect(root.parent_id == null and root.timestamp_ms == null);
    try t.expectEqualStrings("selected bookmark", root.label.?);
    try t.expectEqualStrings("ordinary selected answer", answer.content);
    try t.expectEqualStrings("m1", answer.parent_id.?);
    try t.expectEqual(@as(?i64, answer_ms), answer.timestamp_ms);
    try t.expect(answer.continuation == null and restored.entry("m3") == null and restored.entry("m4") == null);
    try t.expect(std.mem.indexOf(u8, exported, "inactive sibling content") == null);
    try t.expect(std.mem.indexOf(u8, exported, "inactive projected fixture") == null);
    try t.expect(std.mem.indexOf(u8, exported, "excluded private continuation fixture") == null);
}

test "SDK strict live archive refuses incomplete review backing and projection and unwinds allocation faults" {
    const t = std.testing;
    const a = t.allocator;
    const StrictArchiveAllocationFault = struct {
        fn attempt(allocator: Allocator, owner: *AgentSession, checkpoint: ActiveHistoryCheckpoint) !void {
            const result = try owner.exportUnprojectedActiveBranchJsonl(allocator, checkpoint, 0);
            defer allocator.free(result);
            try t.expect(result.len != 0);
        }

        fn sweep(backing: Allocator, owner: *AgentSession, checkpoint: ActiveHistoryCheckpoint) !void {
            var baseline = t.FailingAllocator.init(backing, .{});
            try attempt(baseline.allocator(), owner, checkpoint);
            if (baseline.has_induced_failure or baseline.alloc_index == 0)
                return error.InvalidArchiveAllocationBaseline;
            try t.expectEqual(baseline.allocated_bytes, baseline.freed_bytes);

            for (0..baseline.alloc_index) |ordinal| {
                var fault = t.FailingAllocator.init(backing, .{ .fail_index = ordinal });
                attempt(fault.allocator(), owner, checkpoint) catch |err| {
                    switch (err) {
                        error.OutOfMemory, error.WriteFailed => {},
                        else => return err,
                    }
                    // The allocating writer reports capacity OOM as WriteFailed.
                    // Either tag is only valid here after an actual injection.
                    if (!fault.has_induced_failure) return error.ArchiveAllocationFailureWasNotInjected;
                    try t.expectEqual(fault.allocated_bytes, fault.freed_bytes);
                    continue;
                };
                return error.ExpectedInjectedArchiveAllocationFailure;
            }
        }
    };
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "strict-live-refusals" });
    defer live.deinit();
    var another = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "strict-other-owner" });
    defer another.deinit();
    var refuses_allocations = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    const no_output = refuses_allocations.allocator();

    const tree = &live.store.session;
    const root = try tree.appendMessage(null, "user", "held root", null, null);
    const start = try live.checkpointActiveHistory();
    const selected = try tree.appendMessage(root, "assistant", "held selected answer", null, null);
    const sibling = try tree.appendMessage(root, "assistant", "excluded ordinary sibling", null, null);
    try tree.setTip(selected);
    tree.dirty = false;
    const checkpoint = try live.checkpointActiveHistory();
    var page = try live.getActiveHistoryPage(a, start, .{ .max_rows = 8, .max_copy_bytes = 1024 });
    defer page.deinit();
    try t.expectEqual(checkpoint.ordinal, page.continuation.ordinal);
    try t.expect(page.continuation.rows_before < checkpoint.rows_before);
    try t.expectError(error.StaleActiveHistoryCheckpoint, live.exportUnprojectedActiveBranchJsonl(no_output, page.continuation, 0));

    const foreign_stamp = try another.checkpointActiveHistory();
    var wrong_owner = checkpoint;
    wrong_owner.stamp = foreign_stamp.stamp;
    try t.expectError(error.StaleActiveHistoryCheckpoint, live.exportUnprojectedActiveBranchJsonl(no_output, wrong_owner, 0));
    {
        live.running = true;
        defer live.running = false;
        try t.expectError(error.AgentBusy, live.exportUnprojectedActiveBranchJsonl(no_output, checkpoint, 0));
    }
    try live.queue.push(.followUp, "held fictional pending", false);
    const pending = live.inspectPendingQueue(null).?;
    try t.expectError(error.PendingMessages, live.exportUnprojectedActiveBranchJsonl(no_output, checkpoint, 0));
    try t.expectEqualDeep(pending, live.inspectPendingQueue(null).?);
    try live.clearQueue();
    {
        tree.foreign_source = true;
        defer tree.foreign_source = false;
        try t.expectError(error.UnprojectedNativeArchiveRequired, live.exportUnprojectedActiveBranchJsonl(no_output, checkpoint, 0));
    }
    try t.expect(!refuses_allocations.has_induced_failure);

    const left_id_pointer = tree.entry(selected).?.id.ptr;
    const original_next = tree.next_seq;
    try t.expectError(error.OutOfMemory, live.exportUnprojectedActiveBranchJsonl(no_output, checkpoint, 0));
    try t.expect(refuses_allocations.has_induced_failure);
    try StrictArchiveAllocationFault.sweep(a, &live, checkpoint);
    try t.expectEqualDeep(checkpoint, try live.checkpointActiveHistory());
    try t.expectEqualStrings(selected, tree.lastEntryId().?);
    try t.expectEqualStrings("held selected answer", tree.entry(selected).?.content);
    try t.expectEqualStrings("excluded ordinary sibling", tree.entry(sibling).?.content);
    try t.expect(tree.entry(selected).?.id.ptr == left_id_pointer and tree.next_seq == original_next and !tree.dirty);

    const projected_ancestor_id = try tree.append(.{ .id = "", .parent_id = selected, .kind = .replay, .role = "user", .content = "ineligible projected ancestor" });
    const ordinary_child = try tree.appendMessage(projected_ancestor_id, "assistant", "ordinary row after replay", null, null);
    const projected = try live.checkpointActiveHistory();
    try t.expectError(error.ActiveArchiveRequiresProjection, live.exportUnprojectedActiveBranchJsonl(a, projected, 0));
    try t.expectEqualStrings(ordinary_child, tree.lastEntryId().?);
    try t.expectEqualDeep(projected, try live.checkpointActiveHistory());

    try live.store.resetLeaf(t.io);
    const empty = try live.checkpointActiveHistory();
    try t.expectEqual(@as(usize, 5), try live.getEntryCount());
    var empty_allocations = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    try t.expectError(error.NoActiveMessage, live.exportUnprojectedActiveBranchJsonl(empty_allocations.allocator(), empty, 0));
    try t.expect(!empty_allocations.has_induced_failure and live.store.session.lastEntryId() == null);
    try t.expectEqualDeep(empty, try live.checkpointActiveHistory());
    try t.expect(live.store.path == null and mock.index == 0);
}

test "SDK archive views isolate siblings, copy drafts, reset authority and never request on import" {
    const a = std.testing.allocator;
    const native =
        \\{"type":"header","id":"untrusted","cwd":"not-a-real-dir","parentSession":"other.jsonl","tipId":"m2"}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"origin"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"assistant","content":"visible"}
        \\{"type":"message","id":"m3","parentId":"m1","role":"user","content":"/quit"}
    ;
    var mock = try ai.mock.MockModel.loadFromJson(a,
        \\[{"expect":{"tools":[],"roles":["system","user","assistant","user"],"message_count":4},"content":"new"}]
    );
    defer mock.deinit(a);
    var session = try createAgentSession(a, std.testing.io, .{ .client = mock.client(), .id = "original" });
    defer session.deinit();
    try std.testing.expect(try session.getLastAssistantText(a) == null);
    try std.testing.expectError(error.UnknownEntry, session.importJsonl(native, .{ .leaf = "missing" }));
    try std.testing.expectEqualStrings("original", (try session.stats()).sessionId);
    var active = try inspectJsonl(a, native, .active);
    defer active.deinit();
    try std.testing.expectEqual(2, active.entries.len);
    try std.testing.expectEqualStrings("visible", active.entries[1].content);
    var alt = try inspectJsonl(a, native, .{ .leaf = "m3" });
    defer alt.deinit();
    try std.testing.expectEqual(2, alt.entries.len);
    try std.testing.expectEqualStrings("/quit", alt.entries[1].content);
    try session.importJsonl(native, .tree);
    try std.testing.expect(session.store.session.parent_session == null);
    try std.testing.expect(!std.mem.eql(u8, "untrusted", (try session.stats()).sessionId));
    try std.testing.expectEqualStrings(".", session.cwd);
    try std.testing.expectEqualStrings(".", session.store.session.cwd);
    var forks = try session.getUserMessagesForForking(a);
    defer forks.deinit();
    const last = (try session.getLastAssistantText(a)).?;
    defer a.free(last);
    const pi = try session.exportTreeJsonl(a);
    defer a.free(pi);
    try session.importJsonl(pi, .active);
    try std.testing.expectEqual(0, mock.index);
    try std.testing.expectEqual(2, (try session.stats()).totalMessages);
    var result = try session.prompt("more", null);
    defer result.deinit(a);
    try std.testing.expectEqualStrings("new", result.final_text);
    try std.testing.expectEqualStrings("visible", last);
    try std.testing.expectEqual(2, forks.messages.len);
    try std.testing.expectEqualStrings("m3", forks.messages[1].entryId);
    try std.testing.expectEqualStrings("/quit", forks.messages[1].text);
}

test "SDK Pi import preserves the old branch on a late Store allocation failure" {
    const t = std.testing;
    const a = t.allocator;
    const archive =
        \\{"type":"session","id":"fixture-source","version":3,"cwd":"source-fixture-metadata"}
        \\{"type":"message","id":"import-root","parentId":null,"message":{"role":"user","content":"fictional archive question"}}
        \\{"type":"message","id":"import-selected","parentId":"import-root","message":{"role":"assistant","content":"selected archive answer"}}
        \\{"type":"message","id":"import-sibling","parentId":"import-root","message":{"role":"assistant","content":"inactive archive answer"}}
    ;
    const view: ArchiveView = .{ .leaf = "import-selected" };
    const Witness = struct {
        attempts: usize = 0,
        changes: usize = 0,
        last_change: ?NativeSessionChange = null,

        fn unexpectedRequest(raw: *anyopaque) anyerror!ai.ModelResponse {
            const witness: *@This() = @ptrCast(@alignCast(raw));
            witness.attempts += 1;
            return error.UnexpectedImportModelCall;
        }

        fn refuseCompletion(raw: *anyopaque, _: Allocator, _: []const ai.ChatMessage, _: []const u8) anyerror!ai.ModelResponse {
            return unexpectedRequest(raw);
        }

        fn refuseStream(raw: *anyopaque, _: Allocator, _: []const ai.ChatMessage, _: []const u8, _: @import("ai/sse.zig").Sink) anyerror!ai.ModelResponse {
            return unexpectedRequest(raw);
        }

        fn lifecycle(_: ?*anyopaque, _: NativeLifecycleEvent) void {}

        fn committed(raw: ?*anyopaque, change: NativeSessionChange) void {
            const witness: *@This() = @ptrCast(@alignCast(raw.?));
            witness.changes += 1;
            witness.last_change = change;
        }

        fn options(witness: *@This()) Options {
            return .{
                .id = "old-import-owner",
                .cwd = "local-owner-fixture",
                .client = .{ .ptr = witness, .completeFn = refuseCompletion, .streamFn = refuseStream },
                .native_extension = .{
                    .id = "fixture.import",
                    .manifest = "{\"id\":\"fixture.import\",\"version\":2,\"capabilities\":[\"lifecycle\",\"session-transitions\"]}",
                    .context = witness,
                    .receive = lifecycle,
                    .observe_session = committed,
                },
            };
        }

        fn seed(owner: *AgentSession) !void {
            const old = &owner.store.session;
            const origin = try old.appendMessage(null, "user", "original root", null, null);
            const chosen = try old.appendMessage(origin, "assistant", "selected original", null, null);
            _ = try old.appendMessage(origin, "assistant", "inactive original", null, null);
            try old.setTip(chosen);
        }
    };

    // Count backing allocations with both resizing paths disabled. The
    // separate parse count is a lower frontier, not the injected operation.
    var parse_probe = t.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
    const parse_allocs = parsed: {
        var selected = try agent.Session.parseArchive(parse_probe.allocator(), archive, view);
        defer selected.deinit();
        try t.expectEqualStrings("import-selected", selected.lastEntryId().?);
        break :parsed parse_probe.alloc_index;
    };
    try t.expect(parse_allocs != 0 and !parse_probe.has_induced_failure);
    try t.expectEqual(@as(usize, 0), parse_probe.resize_index);
    try t.expectEqual(parse_probe.allocated_bytes, parse_probe.freed_bytes);

    var measured = t.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
    const import_allocs = counted: {
        var measured_changes: Witness = .{};
        var control_owner = try createAgentSession(measured.allocator(), t.io, measured_changes.options());
        defer control_owner.deinit();
        try Witness.seed(&control_owner);
        const start = measured.alloc_index;
        try control_owner.importJsonl(archive, view);
        try t.expectEqualStrings("import-selected", control_owner.store.session.lastEntryId().?);
        try t.expectEqual(@as(usize, 1), measured_changes.changes);
        try t.expectEqual(@as(?NativeSessionChange, .imported), measured_changes.last_change);
        try t.expectEqual(@as(usize, 0), measured_changes.attempts);
        break :counted measured.alloc_index - start;
    };
    try t.expect(!measured.has_induced_failure and import_allocs > parse_allocs + 2);
    try t.expectEqual(@as(usize, 0), measured.resize_index);
    try t.expectEqual(measured.allocated_bytes, measured.freed_bytes);

    var injected = t.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
    {
        var seen: Witness = .{};
        var live = try createAgentSession(injected.allocator(), t.io, seen.options());
        defer live.deinit();
        try Witness.seed(&live);
        const checkpoint = try live.checkpointActiveHistory();
        var old_history = try live.getEntries(a);
        defer old_history.deinit();
        try t.expectEqual(@as(usize, 3), old_history.entries.len);
        try t.expectEqualStrings(old_history.entries[1].id, old_history.leaf.?);
        try t.expectEqualStrings("inactive original", old_history.entries[2].content);
        const old_dirty = live.store.session.dirty;
        const old_outstanding = injected.allocated_bytes - injected.freed_bytes;

        // A pathless Store's last backing allocation is in its owned fork
        // candidate, after parsing and before the nonallocating swap/notice.
        const late_ordinal = injected.alloc_index + import_allocs - 1;
        {
            const prior_fail = injected.fail_index;
            injected.fail_index = late_ordinal;
            defer injected.fail_index = prior_fail;
            try t.expectError(error.OutOfMemory, live.importJsonl(archive, view));
        }
        try t.expect(injected.has_induced_failure);
        try t.expectEqual(late_ordinal, injected.alloc_index);
        try t.expectEqual(old_outstanding, injected.allocated_bytes - injected.freed_bytes);
        try t.expectEqual(@as(usize, 0), seen.changes);
        try t.expect(seen.last_change == null);
        try t.expectEqual(@as(usize, 0), seen.attempts);
        try t.expect(live.store.path == null and !live.state().running);
        try t.expectEqual(old_dirty, live.store.session.dirty);
        try t.expectEqualStrings("local-owner-fixture", live.store.session.cwd);

        var unchanged = try live.getEntries(a);
        defer unchanged.deinit();
        try t.expectEqualStrings("old-import-owner", unchanged.session_id);
        try t.expectEqualStrings(old_history.leaf.?, unchanged.leaf.?);
        try t.expectEqualDeep(old_history.entries, unchanged.entries);
        var suffix = try live.getActiveEntriesSinceCheckpoint(a, checkpoint);
        defer suffix.deinit();
        try t.expectEqual(@as(usize, 0), suffix.entries.len);
        try t.expectEqualStrings(old_history.leaf.?, suffix.leaf.?);

        const retry_start = injected.alloc_index;
        try live.importJsonl(archive, view);
        try t.expectEqual(import_allocs, injected.alloc_index - retry_start);
        try t.expectEqual(@as(usize, 1), seen.changes);
        try t.expectEqual(@as(?NativeSessionChange, .imported), seen.last_change);
        try t.expectEqual(@as(usize, 0), seen.attempts);
        try t.expect(live.store.path == null and live.store.session.parent_session == null);
        try t.expectEqualStrings("local-owner-fixture", live.store.session.cwd);

        var installed = try live.getEntries(a);
        defer installed.deinit();
        try t.expect(!std.mem.eql(u8, "old-import-owner", installed.session_id));
        try t.expect(!std.mem.eql(u8, "fixture-source", installed.session_id));
        try t.expectEqualStrings("import-selected", installed.leaf.?);
        try t.expectEqual(@as(usize, 2), installed.entries.len);
        try t.expectEqualStrings("import-root", installed.entries[0].id);
        try t.expectEqualStrings("import-selected", installed.entries[1].id);
        try t.expectEqualStrings("selected archive answer", installed.entries[1].content);
        if (live.getActiveEntriesSinceCheckpoint(a, checkpoint)) |unexpected| {
            var owned = unexpected;
            owned.deinit();
            return error.ExpectedStaleImportCheckpoint;
        } else |err| {
            try t.expect(err == error.StaleActiveHistoryCheckpoint);
        }
    }
    try t.expectEqual(@as(usize, 0), injected.resize_index);
    try t.expectEqual(injected.allocated_bytes, injected.freed_bytes);
}

test "SDK lists only its saved project headers and returns an independent snapshot" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(t.io, &buf)];
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{ .client = mock.client() });
    defer live.deinit();
    try t.expectError(error.PersistenceDisabled, live.listSessions(a));
    for ([_][]const u8{ "alpha", "beta" }) |name| {
        var saved = try createAgentSession(a, t.io, .{ .client = mock.client(), .directory = dir, .cwd = name, .id = name });
        defer saved.deinit();
        try saved.setSessionName(name);
    }
    var rows = blk: {
        var session = try createAgentSession(a, t.io, .{ .client = mock.client(), .directory = dir, .cwd = "alpha" });
        defer session.deinit();
        var list = try session.listSessions(a);
        errdefer list.deinit();
        try t.expectEqual(1, list.entries.len);
        try session.switchSession(list.entries[0].id);
        try session.setSessionName("renamed");
        break :blk list;
    };
    defer rows.deinit();
    try t.expectEqualStrings("alpha", rows.entries[0].name);
    try t.expectEqualStrings("alpha", rows.entries[0].id);
    try t.expectEqual(0, mock.index);
}

test "SDK selects owned path-free saved headers and reports bounded incomplete snapshots" {
    const t = std.testing;
    const a = t.allocator;
    var first_id = "alpha-one".*;
    var first_name = "Shared title".*;
    const saved_headers = [_]agent.session.SessionInfo{
        .{ .path = "/fiction/never-open", .id = &first_id, .name = &first_name, .first_message = "only in a fictional transcript" },
        .{ .path = "/fiction/malformed-id", .id = "not/a/session", .name = "Shared title" },
        .{ .path = "/fiction/another-ignored-path", .id = "alpha-two", .name = "Shared title" },
        .{ .path = "/fiction/case", .id = "case-lower", .name = "shared title" },
        .{ .path = "/fiction/invalid-title", .id = "id-no-title", .name = "\x1bunsafe" },
    };
    const snapshot: SessionList = .{ .allocator = a, .entries = &saved_headers };
    try t.expect(!@hasField(SelectedSessionHeader, "path"));
    try t.expect(!@hasField(SelectedSessionHeader, "first_message"));

    var bounded = try snapshot.selectHeaders(a, .{ .exact_title = "Shared title" }, 1);
    defer bounded.deinit();
    try t.expectEqual(@as(usize, 1), bounded.entries.len);
    try t.expectEqual(@as(usize, 3), bounded.inspected);
    try t.expectEqual(.result_limit, bounded.completion);

    var lowercase = try snapshot.selectHeaders(a, .{ .exact_title = "shared title" }, 1);
    defer lowercase.deinit();
    try t.expectEqual(.complete, lowercase.completion);
    try t.expectEqualStrings("case-lower", lowercase.entries[0].id);
    var without_title = try snapshot.selectHeaders(a, .{ .exact_id = "id-no-title" }, 1);
    defer without_title.deinit();
    try t.expectEqual(.complete, without_title.completion);
    try t.expectEqualStrings("id-no-title", without_title.entries[0].id);
    try t.expect(without_title.entries[0].title == null);

    var body_only = try snapshot.selectHeaders(a, .{ .exact_title = "only in a fictional transcript" }, 1);
    defer body_only.deinit();
    try t.expectEqual(@as(usize, 0), body_only.entries.len);
    try t.expectEqual(@as(usize, saved_headers.len), body_only.inspected);
    try t.expectEqual(.complete, body_only.completion);
    try t.expectError(error.InvalidSessionId, snapshot.selectHeaders(a, .{ .exact_id = "../would-be-path" }, 1));
    try t.expectError(error.InvalidSessionHeaderQuery, snapshot.selectHeaders(a, .{ .exact_title = "\x1b" }, 1));
    try t.expectError(error.InvalidSessionHeaderLimit, snapshot.selectHeaders(a, .{ .exact_id = "alpha-one" }, 0));
    try t.expectError(error.InvalidSessionHeaderLimit, snapshot.selectHeaders(a, .{ .exact_id = "alpha-one" }, max_snapshot_header_results + 1));

    first_id[0] = 'x';
    first_name[0] = 'x';
    try t.expectEqualStrings("alpha-one", bounded.entries[0].id);
    try t.expectEqualStrings("Shared title", bounded.entries[0].title.?);

    const large = try a.alloc(agent.session.SessionInfo, max_snapshot_header_scan + 1);
    defer a.free(large);
    for (large) |*header| header.* = .{ .path = "/fiction/not-used", .id = "nonmatch", .name = "other" };
    large[large.len - 1].id = "outside-scan";
    const many: SessionList = .{ .allocator = a, .entries = large };
    var incomplete = try many.selectHeaders(a, .{ .exact_id = "outside-scan" }, 1);
    defer incomplete.deinit();
    try t.expectEqual(@as(usize, 0), incomplete.entries.len);
    try t.expectEqual(max_snapshot_header_scan, incomplete.inspected);
    try t.expectEqual(.scan_limit, incomplete.completion);
}

test "SDK literal saved title search copies only admitted Unicode headers in snapshot order" {
    const t = std.testing;
    const a = t.allocator;
    var first_id = "z-tied".*;
    var first_title = "Lead CAFÉ [1].".*;
    const title_rows = [_]agent.session.SessionInfo{
        .{ .path = "/fiction/CAFÉ [1].", .id = "path-only", .name = "not a match" },
        .{ .path = "/fiction/body", .id = "body-only", .name = "not a match", .first_message = "CAFÉ [1]." },
        .{ .path = "/fiction/first", .id = &first_id, .name = &first_title },
        .{ .path = "/fiction/bad-id", .id = "bad/id", .name = "CAFÉ [1]." },
        .{ .path = "/fiction/hidden", .id = "hidden-title", .name = "\u{202e}CAFÉ [1]." },
        .{ .path = "/fiction/invalid", .id = "invalid-title", .name = "CAFÉ [1].\xff" },
        .{ .path = "/fiction/regex", .id = "regex-decoy", .name = "CAFÉ 1x" },
        .{ .path = "/fiction/decomposed", .id = "decomposed", .name = "CAFE\u{0301} [1]." },
        .{ .path = "/fiction/second", .id = "a-tied", .name = "Lead CAFÉ [1]." },
        .{ .path = "/fiction/untitled", .id = "untitled", .name = "" },
    };
    const snapshot: SessionList = .{ .allocator = a, .entries = &title_rows };
    try t.expect(!@hasField(SelectedSessionHeader, "path"));
    try t.expect(!@hasField(SelectedSessionHeader, "first_message"));

    var limited = try snapshot.searchHeadersByLiteralTitle(a, "café [1].", 1);
    defer limited.deinit();
    try t.expectEqual(@as(usize, 1), limited.entries.len);
    try t.expectEqual(@as(usize, 9), limited.inspected);
    try t.expectEqual(.result_limit, limited.completion);

    var matched = try snapshot.searchHeadersByLiteralTitle(a, "café [1].", 64);
    defer matched.deinit();
    try t.expectEqual(@as(usize, 2), matched.entries.len);
    try t.expectEqual(@as(usize, title_rows.len), matched.inspected);
    try t.expectEqual(.complete, matched.completion);
    @memset(&first_id, 'x');
    @memset(&first_title, 'x');
    try t.expectEqualStrings("z-tied", limited.entries[0].id);
    try t.expectEqualStrings("Lead CAFÉ [1].", limited.entries[0].title.?);
    try t.expectEqualStrings("z-tied", matched.entries[0].id);
    try t.expectEqualStrings("Lead CAFÉ [1].", matched.entries[0].title.?);
    try t.expectEqualStrings("a-tied", matched.entries[1].id);
    try t.expectEqualStrings("Lead CAFÉ [1].", matched.entries[1].title.?);
}

test "SDK literal saved title search preserves header caps and allocation rollback" {
    const t = std.testing;
    const a = t.allocator;
    const title_rows = try a.alloc(agent.session.SessionInfo, max_snapshot_header_scan + 1);
    defer a.free(title_rows);
    for (title_rows) |*header| header.* = .{ .path = "/fiction/never-open", .id = "in-bound", .name = "different" };
    title_rows[title_rows.len - 1].id = "outside-scan";
    title_rows[title_rows.len - 1].name = "Literal red";
    const snapshot: SessionList = .{ .allocator = a, .entries = title_rows };

    const oversized_literal = [_]u8{'x'} ** 257;
    var refuse_allocation = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    const refuse_allocator = refuse_allocation.allocator();
    try t.expectError(error.InvalidSessionHeaderLimit, snapshot.searchHeadersByLiteralTitle(refuse_allocator, "", 0));
    try t.expectError(error.InvalidSessionHeaderLimit, snapshot.searchHeadersByLiteralTitle(refuse_allocator, "Literal red", 65));
    for ([_][]const u8{ "", "   ", "\x1b", "\xff", &oversized_literal }) |query| {
        try t.expectError(error.InvalidSessionHeaderQuery, snapshot.searchHeadersByLiteralTitle(refuse_allocator, query, 1));
    }
    try t.expect(!refuse_allocation.has_induced_failure);

    var no_hits = try snapshot.searchHeadersByLiteralTitle(a, "LITERAL red", 64);
    defer no_hits.deinit();
    try t.expectEqual(@as(usize, 0), no_hits.entries.len);
    try t.expectEqual(@as(usize, 4096), no_hits.inspected);
    try t.expectEqual(.scan_limit, no_hits.completion);

    for (title_rows[0..64]) |*header| header.name = "Literal red";
    var exact_fit = try snapshot.searchHeadersByLiteralTitle(a, "LITERAL red", 64);
    defer exact_fit.deinit();
    try t.expectEqual(@as(usize, 64), exact_fit.entries.len);
    try t.expectEqual(@as(usize, 4096), exact_fit.inspected);
    try t.expectEqual(.scan_limit, exact_fit.completion);

    title_rows[64].name = "Literal red";
    var result_cap = try snapshot.searchHeadersByLiteralTitle(a, "LITERAL red", 64);
    defer result_cap.deinit();
    try t.expectEqual(@as(usize, 64), result_cap.entries.len);
    try t.expectEqual(@as(usize, 65), result_cap.inspected);
    try t.expectEqual(.result_limit, result_cap.completion);

    const fault_window: SessionList = .{ .allocator = a, .entries = title_rows[0..64] };
    const TitleSelectionFault = struct {
        fn copy(result_allocator: Allocator, admitted: *const SessionList) !void {
            var owned = try admitted.searchHeadersByLiteralTitle(result_allocator, "LITERAL red", 64);
            defer owned.deinit();
            try t.expectEqual(@as(usize, 64), owned.entries.len);
            try t.expectEqual(@as(usize, 64), owned.inspected);
            try t.expectEqual(.complete, owned.completion);
            try t.expectEqualStrings("in-bound", owned.entries[0].id);
            try t.expectEqualStrings("Literal red", owned.entries[63].title.?);
        }
    };
    try t.checkAllAllocationFailures(a, TitleSelectionFault.copy, .{&fault_window});
    try t.expectEqualStrings("in-bound", title_rows[0].id);
    try t.expectEqualStrings("Literal red", title_rows[63].name);
    try t.expectEqualStrings("outside-scan", title_rows[4096].id);
    try TitleSelectionFault.copy(a, &fault_window);
}

test "SDK cancels exactly one retry, never broadens permission and recovers in the same history" {
    const t = std.testing;
    const a = t.allocator;
    const Observer = struct {
        session: *AgentSession,
        canceled: bool = false,
        ended: bool = false,
        fn receive(raw: ?*anyopaque, e: Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (e.kind == .auto_retry_start) {
                self.canceled = self.session.isRetrying() and self.session.abortRetry();
            }
            if (e.kind == .auto_retry_end) {
                self.ended = e.is_error and std.mem.eql(u8, e.text, "RetryCancelled") and !self.session.isRetrying();
            }
        }
    };
    var client = try ai.mock.MockModel.loadFromJson(a,
        \\[{"failure":"rate_limit"}, {"failure":"unavailable"}, {"failure":"rate_limit"},
        \\ {"content":"fresh","expect":{"roles":["system","user"],"message_count":2,"last_contains":"new"}}]
    );
    defer client.deinit(a);
    var plain = try createAgentSession(a, t.io, .{ .client = client.client() });
    defer plain.deinit();
    try t.expectError(error.RetryNotGranted, plain.setAutoRetryEnabled(true));
    try t.expect(!plain.autoRetryEnabled());

    var session = try createAgentSession(a, t.io, .{
        .client = client.client(),
        .retry = .{ .enabled = true, .max_retries = 1, .base_delay_ms = 10 },
    });
    defer session.deinit();
    var observer = Observer{ .session = &session };
    try t.expect(!session.abortRetry());
    try t.expectError(error.RetryCancelled, session.prompt("cancel", .{ .context = &observer, .receive = Observer.receive }));
    try t.expect(observer.canceled and observer.ended);
    try t.expect(!session.isRetrying() and !session.abortRetry() and session.autoRetryEnabled());
    try t.expectEqual(1, client.index);
    try session.setAutoRetryEnabled(false);
    try t.expectError(error.ProviderUnavailable, session.prompt("no replay", null));
    try t.expectEqual(2, client.index);
    try session.setAutoRetryEnabled(true);
    var result = try session.prompt("new", null);
    defer result.deinit(a);
    try t.expectEqual(2, result.turns);
    try t.expectEqualStrings("fresh", result.final_text);
}

test "SDK idle retry limit narrows and restores only the original constructor grant" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    const admitted: agent.loop.RetryPolicy = .{
        .enabled = true,
        .max_retries = 3,
        .base_delay_ms = 25,
        .max_agent_delay_ms = 40,
    };
    var live = try createAgentSession(a, t.io, .{
        .client = mock.client(),
        .id = "fictional-retry-limit",
        .retry = admitted,
        .max_turns = 7,
    });
    defer live.deinit();
    try t.expectEqualDeep(admitted, live.config.retry);

    var expected = admitted;
    try live.setAutoRetryLimit(2);
    expected.max_retries = 2;
    try t.expectEqualDeep(expected, live.config.retry);
    try t.expect(live.autoRetryEnabled());
    try t.expectError(error.RetryLimitExceedsGrant, live.setAutoRetryLimit(4));
    try t.expectEqualDeep(expected, live.config.retry);

    try live.setAutoRetryLimit(0);
    expected.max_retries = 0;
    try t.expectEqualDeep(expected, live.config.retry);
    try t.expect(!live.autoRetryEnabled());
    try live.setAutoRetryEnabled(true);
    try t.expectEqualDeep(expected, live.config.retry);
    try t.expect(!live.autoRetryEnabled());

    try live.setAutoRetryLimit(1);
    expected.max_retries = 1;
    try t.expectEqualDeep(expected, live.config.retry);
    try t.expect(live.autoRetryEnabled());
    try live.setAutoRetryEnabled(false);
    expected.enabled = false;
    try live.setAutoRetryLimit(3);
    expected.max_retries = 3;
    try t.expectEqualDeep(expected, live.config.retry);
    try t.expect(!live.autoRetryEnabled());
    try live.setAutoRetryEnabled(true);
    try t.expectEqualDeep(admitted, live.config.retry);
    try t.expect(live.autoRetryEnabled());

    try live.queue.push(.steer, "fictional pending draft", false);
    const before_pending = live.inspectPendingQueue(null) orelse return error.MissingRetryLimitFixtureInventory;
    try t.expectError(error.PendingMessages, live.setAutoRetryLimit(0));
    try t.expectError(error.PendingMessages, live.setAutoRetryEnabled(false));
    try t.expectEqualDeep(admitted, live.config.retry);
    {
        live.running = true;
        defer live.running = false;
        try t.expectError(error.AgentBusy, live.setAutoRetryLimit(4));
        try t.expectError(error.AgentBusy, live.setAutoRetryEnabled(false));
        try t.expectEqualDeep(admitted, live.config.retry);
    }
    try t.expectEqual(@as(usize, 1), live.pending());
    try t.expect(live.inspectPendingQueue(before_pending.revision) == null);
    try t.expectEqual(@as(usize, 7), live.config.max_turns);
    try t.expect(!live.isRetrying());

    var disabled = try createAgentSession(a, t.io, .{
        .client = mock.client(),
        .id = "fictional-retry-disabled",
        .retry = .{ .enabled = false, .max_retries = 3 },
    });
    defer disabled.deinit();
    const disabled_policy = disabled.config.retry;
    try t.expectError(error.RetryNotGranted, disabled.setAutoRetryLimit(0));
    try t.expectError(error.RetryNotGranted, disabled.setAutoRetryLimit(1));
    try t.expectError(error.RetryNotGranted, disabled.setAutoRetryEnabled(true));
    try t.expectEqualDeep(disabled_policy, disabled.config.retry);

    var initially_zero = try createAgentSession(a, t.io, .{
        .client = mock.client(),
        .id = "fictional-retry-no-budget",
        .retry = .{ .enabled = true, .max_retries = 0 },
    });
    defer initially_zero.deinit();
    const no_budget = initially_zero.config.retry;
    try t.expectError(error.RetryNotGranted, initially_zero.setAutoRetryLimit(1));
    try t.expectError(error.RetryNotGranted, initially_zero.setAutoRetryEnabled(true));
    try t.expectEqualDeep(no_budget, initially_zero.config.retry);
    try t.expect(!initially_zero.autoRetryEnabled() and !disabled.autoRetryEnabled());
    try t.expect(mock.index == 0 and live.store.path == null and disabled.store.path == null and initially_zero.store.path == null);
}

test "imported SDK history is discoverable only under its local project" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(t.io, &buf)];
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var session = try createAgentSession(a, t.io, .{ .client = mock.client(), .directory = dir, .cwd = "local" });
    defer session.deinit();
    try session.importJsonl(
        \\{"type":"header","id":"input","cwd":"foreign","parentSession":"other.jsonl"}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"private"}
    , .active);
    var list = try session.listSessions(a);
    defer list.deinit();
    try t.expectEqual(1, list.entries.len);
    try t.expectEqualStrings((try session.stats()).sessionId, list.entries[0].id);
    const foreign = try agent.session.listSessionsForCwd(a, t.io, dir, "foreign");
    defer agent.session.freeSessions(a, foreign);
    try t.expectEqual(0, foreign.len);
    try session.switchSession(list.entries[0].id);
    try t.expect(session.store.session.parent_session == null);
    try t.expectEqualStrings("local", session.store.session.cwd);
    var hits = try session.searchSessions(a, .{ .query = "PRIVATE", .preview = true });
    defer hits.deinit();
    try t.expectEqual(1, hits.entries.len);
    try t.expectEqualStrings("private", hits.entries[0].first_message.?);
    const location = hits.entries[0].match.?;
    try t.expect(location.source == .user and location.offsetBytes == 0 and location.row.? == 1);
    try t.expectEqualStrings("m1", location.entryId.?);
    try t.expect(!hits.truncated and hits.skipped == 0);
    try t.expectEqual(0, mock.index);
}

test "SDK subscription ownership survives unrelated sessions and issuer saturation" {
    const t = std.testing;
    const a = t.allocator;
    const Ignore = struct {
        fn receive(_: ?*anyopaque, _: Event) void {}
    };
    const listener: Listener = .{ .receive = Ignore.receive };

    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    const options: Options = .{ .client = mock.client(), .id = "same-fictional-session-label" };
    var left = try createAgentSession(a, t.io, options);
    defer left.deinit();
    var right = try createAgentSession(a, t.io, options);
    defer right.deinit();
    const left_first = try left.subscribe(listener);
    const right_first = try right.subscribe(listener);
    const left_second = try left.subscribe(listener);
    try t.expect(left_first != right_first and left_first != left_second and right_first != left_second);
    try t.expect(!left.unsubscribe(right_first) and !right.unsubscribe(left_first));
    try t.expectEqual(left_first, left.observers.items[0].key);
    try t.expectEqual(left_second, left.observers.items[1].key);
    try t.expectEqual(right_first, right.observers.items[0].key);
    try t.expect(left.observers.items[0].listener != null and right.observers.items[0].listener != null);

    {
        left.running = true;
        defer left.finishDelivery();
        try t.expectError(error.AgentBusy, left.subscribe(listener));
        try t.expect(!left.unsubscribe(right_first));
        try t.expect(left.unsubscribe(left_first));
        try t.expect(left.observers.items[0].listener == null);
        try t.expect(!left.unsubscribe(left_first));
        try t.expectEqual(left_second, left.observers.items[1].key);
    }
    try t.expectEqual(@as(usize, 1), left.observers.items.len);
    try t.expectEqual(left_second, left.observers.items[0].key);
    try t.expect(left.unsubscribe(left_second) and right.unsubscribe(right_first));

    const retired = blk: {
        var temporary = try createAgentSession(a, t.io, options);
        defer temporary.deinit();
        break :blk try temporary.subscribe(listener);
    };
    var replacement = try createAgentSession(a, t.io, options);
    defer replacement.deinit();
    const new_token = try replacement.subscribe(listener);
    try t.expect(new_token != retired and !replacement.unsubscribe(retired));
    try t.expect(replacement.unsubscribe(new_token));

    const last = std.math.maxInt(u64);
    var dedicated: SubscriptionIssuer = .{ .next_number = std.atomic.Value(u64).init(last - 1) };
    try t.expect(!dedicated.exhausted());
    try t.expectEqual(@as(u64, last - 1), @intFromEnum(try dedicated.issue()));
    try t.expect(dedicated.exhausted());
    try t.expectError(error.TooManyListeners, dedicated.issue());
    try t.expectError(error.TooManyListeners, dedicated.issue());
    try t.expectEqual(@as(u64, last), dedicated.next_number.load(.monotonic));

    try t.expectEqual(@as(usize, 0), mock.index);
    try t.expect(left.store.path == null and right.store.path == null and replacement.store.path == null);
}

test "SDK ordered subscriptions support immediate removal, callback status and single-call listeners" {
    const t = std.testing;
    const a = t.allocator;
    const EventProbe = struct {
        session: *AgentSession,
        next: Subscription = undefined,
        own: Subscription = undefined,
        order: [12]u8 = undefined,
        n: usize = 0,
        busy: bool = false,
        removed: bool = false,
        fn first(ctx: ?*anyopaque, event: Event) void {
            const p: *@This() = @ptrCast(@alignCast(ctx.?));
            if (event.kind != .user) return;
            p.order[p.n] = 'a';
            p.n += 1;
            const status = p.session.state();
            if (p.session.subscribe(.{ .context = ctx, .receive = first })) |_| {} else |err| {
                p.busy = err == error.AgentBusy and status.running and !status.retrying and
                    status.active_leaf != null and std.mem.eql(u8, status.active_leaf.?, event.entry_id.?);
            }
            p.removed = p.session.unsubscribe(p.next) and p.session.unsubscribe(p.own);
        }
        fn regular(ctx: ?*anyopaque, event: Event) void {
            const p: *@This() = @ptrCast(@alignCast(ctx.?));
            if (event.kind != .user) return;
            p.order[p.n] = 'b';
            p.n += 1;
        }
        fn local(ctx: ?*anyopaque, event: Event) void {
            const p: *@This() = @ptrCast(@alignCast(ctx.?));
            if (event.kind != .user) return;
            p.order[p.n] = 'c';
            p.n += 1;
        }
    };
    var mock = try ai.mock.MockModel.loadFromJson(a,
        \\[{"failure":"interrupted"},{"content":"second"},{"content":"third"}]
    );
    defer mock.deinit(a);
    var s = try createAgentSession(a, t.io, .{ .client = mock.client(), .model = "fixture" });
    defer s.deinit();
    var p = EventProbe{ .session = &s };
    p.own = try s.subscribe(.{ .context = &p, .receive = EventProbe.first });
    p.next = try s.subscribe(.{ .context = &p, .receive = EventProbe.regular });
    const lasting = try s.subscribe(.{ .context = &p, .receive = EventProbe.regular });
    const local = Listener{ .context = &p, .receive = EventProbe.local };
    try t.expectError(error.IncompleteStream, s.prompt("first", local));
    try t.expect(p.busy and p.removed);
    try t.expect(!s.unsubscribe(p.next) and !s.unsubscribe(p.own));
    try t.expect(!s.state().running and s.state().active_leaf == null);
    try s.newSession();
    var second = try s.prompt("two", null);
    defer second.deinit(a);
    try t.expect(s.unsubscribe(lasting));
    var third = try s.prompt("three", local);
    defer third.deinit(a);
    try t.expectEqualStrings("abcbc", p.order[0..p.n]);
    try t.expectEqualStrings("fixture", s.state().model.?);
}

test "SDK ordinary completion notifications follow successful Store save" {
    const t = std.testing;
    const a = t.allocator;
    const reply = "fictional reply";
    const staged: CustomMessage = .{ .custom_type = "deferred-fixture", .content = "owned note after old turn", .display = false };
    const CompletionSaveWitness = struct {
        owner: *AgentSession = undefined,
        replacement: ?*AgentSession = null,
        events: [8]agent.EventKind = undefined,
        registered: usize = 0,
        local: usize = 0,
        completions: usize = 0,
        outcomes: usize = 0,
        outcome: ?NativePromptOutcome = null,
        done_address: ?usize = null,
        replacement_committed: bool = false,
        staged_once: bool = false,
        clean: bool = true,

        fn lifecycle(_: ?*anyopaque, _: NativeLifecycleEvent) void {}

        fn diskMatches(owner: *const AgentSession) !bool {
            const raw = try Io.Dir.cwd().readFileAlloc(t.io, owner.store.path.?, a, .limited(64 * 1024));
            defer a.free(raw);
            const exact = try owner.store.session.toJsonl(a);
            defer a.free(exact);
            return std.mem.eql(u8, raw, exact);
        }

        fn registeredEvent(raw: ?*anyopaque, event: Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.registered != self.local or self.registered == self.events.len) {
                self.clean = false;
                return;
            }
            self.events[self.registered] = event.kind;
            self.registered += 1;
            const owner = self.owner;
            if (!owner.state().running or self.outcomes != 0) self.clean = false;
            switch (event.kind) {
                .assistant => {
                    if (!owner.store.session.dirty or owner.store.session.entries.items.len != 3)
                        self.clean = false;
                    if (self.replacement) |alternate| {
                        alternate.sendCustomMessage(.{ .custom_type = "winner", .content = "other fictional owner committed", .display = true }) catch {
                            self.clean = false;
                            return;
                        };
                        self.replacement_committed = true;
                    }
                },
                .done => {
                    self.completions += 1;
                    self.done_address = @intFromPtr(event.text.ptr);
                    if (self.replacement != null or !std.mem.eql(u8, event.text, reply) or
                        event.entry_id != null or event.usage != null or owner.store.session.dirty or
                        !owner.store.exists or owner.store.session.entries.items.len != 3 or owner.abort())
                        self.clean = false;
                    const matches = diskMatches(owner) catch false;
                    if (!matches) self.clean = false;
                    t.expectError(error.TurnAlreadyFinished, owner.followUp("closed fictional draft")) catch {
                        self.clean = false;
                    };
                },
                else => {},
            }
        }

        fn localEvent(raw: ?*anyopaque, event: Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.local + 1 != self.registered or self.events[self.local] != event.kind) {
                self.clean = false;
                return;
            }
            self.local += 1;
            if (event.kind == .assistant) {
                const admission = self.owner.stageCustomMessageAfterRun(staged) catch {
                    self.clean = false;
                    return;
                };
                self.staged_once = admission == .staged;
            }
            if (event.kind == .done and (!self.staged_once or self.completions != 1 or
                self.done_address != @as(?usize, @intFromPtr(event.text.ptr))))
                self.clean = false;
        }

        fn promptOutcome(raw: ?*anyopaque, outcome: NativePromptOutcome) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.outcomes += 1;
            self.outcome = outcome;
            if (self.registered != self.local or !self.owner.state().running or
                self.owner.store.session.entries.items.len != 3 or !self.staged_once or
                self.completions != @as(usize, @intFromBool(outcome == .succeeded)))
                self.clean = false;
        }
    };

    for ([_]bool{ false, true }) |refuse| {
        var tmp = t.tmpDir(.{});
        defer tmp.cleanup();
        var path_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
        const directory = path_buffer[0..try tmp.dir.realPath(t.io, &path_buffer)];
        var mock = try ai.mock.MockModel.loadFromJson(a,
            \\[{"chunks":["fictional ","reply"],"expect":{"tools":[]}}]
        );
        defer mock.deinit(a);
        var witness: CompletionSaveWitness = .{};
        const plain: Options = .{
            .client = mock.client(),
            .id = "completion-save-fixture",
            .cwd = directory,
            .directory = directory,
        };
        var observed = plain;
        observed.native_extension = .{
            .id = "completion.fixture",
            .manifest = "{\"id\":\"completion.fixture\",\"version\":1,\"capability\":\"lifecycle-prompt-outcomes\"}",
            .context = &witness,
            .receive = CompletionSaveWitness.lifecycle,
            .observe_prompt = CompletionSaveWitness.promptOutcome,
        };
        var live = try createAgentSession(a, t.io, observed);
        defer live.deinit();
        witness.owner = &live;
        try live.sendCustomMessage(.{ .custom_type = "seed", .content = "original fictional row", .display = false });
        var alternate = try createAgentSession(a, t.io, plain);
        defer alternate.deinit();
        if (refuse) witness.replacement = &alternate;
        const token = try live.subscribe(.{ .context = &witness, .receive = CompletionSaveWitness.registeredEvent });
        var result = live.promptInputWithDeferredCustomMessage(
            .{ .text = "owned fictional request" },
            .{ .context = &witness, .receive = CompletionSaveWitness.localEvent },
        );
        defer result.deinit(a);
        try t.expect(witness.clean and witness.staged_once and witness.outcomes == 1);
        try t.expectEqual(witness.registered, witness.local);
        try t.expectEqual(@as(usize, 1), mock.index);
        try t.expect(!live.state().running and !live.queue.busy() and live.pending() == 0);
        try t.expect(live.deferred_custom_delivery == null and live.unsubscribe(token));
        const before_done = [_]agent.EventKind{ .user, .text_delta, .text_delta, .assistant };
        if (refuse) {
            try t.expectEqualSlices(agent.EventKind, &before_done, witness.events[0..witness.registered]);
            try t.expect(witness.replacement_committed and witness.completions == 0 and witness.done_address == null);
            try t.expectEqual(@as(?NativePromptOutcome, .failed), witness.outcome);
            try t.expect(result.prompt == .run_failed and result.prompt.run_failed == error.SessionChanged);
            try t.expect(result.custom == .discarded and result.custom.discarded == .run_failed);
            try t.expect(live.store.session.dirty and live.store.session.entries.items.len == 3);
            try t.expectEqual(@as(usize, 2), alternate.store.session.entries.items.len);
            try t.expect(try CompletionSaveWitness.diskMatches(&alternate));
        } else {
            try t.expectEqualSlices(agent.EventKind, &(before_done ++ [_]agent.EventKind{.done}), witness.events[0..witness.registered]);
            try t.expect(witness.completions == 1 and !witness.replacement_committed);
            try t.expectEqual(@as(?NativePromptOutcome, .succeeded), witness.outcome);
            try t.expect(result.prompt == .completed and result.custom == .committed);
            try t.expectEqualStrings(reply, result.prompt.completed.final_text);
            try t.expectEqual(@as(?usize, @intFromPtr(result.prompt.completed.final_text.ptr)), witness.done_address);
            try t.expectEqual(@as(usize, 4), live.store.session.entries.items.len);
            try t.expectEqualStrings(staged.content, live.store.session.entries.items[3].content);
            try t.expect(try CompletionSaveWitness.diskMatches(&live));
        }
    }
}

test "SDK controlled per-call listener can stop without interrupting other delivery" {
    const t = std.testing;
    const a = t.allocator;
    const LocalControlProbe = struct {
        session: *AgentSession,
        first_count: usize = 0,
        second_count: usize = 0,
        local_count: usize = 0,
        legacy_count: usize = 0,
        last_kind: ?agent.EventKind = null,
        saw_order: bool = true,
        stop_now: bool = true,
        stop_position: usize = 0,
        reentry_denied: bool = false,

        fn first(raw: ?*anyopaque, event: Event) void {
            const p: *@This() = @ptrCast(@alignCast(raw.?));
            p.saw_order = p.saw_order and p.first_count == p.second_count;
            p.first_count += 1;
            p.last_kind = event.kind;
        }

        fn second(raw: ?*anyopaque, event: Event) void {
            const p: *@This() = @ptrCast(@alignCast(raw.?));
            p.second_count += 1;
            p.saw_order = p.saw_order and p.first_count == p.second_count and p.last_kind == @as(?agent.EventKind, event.kind);
        }

        fn controlled(raw: ?*anyopaque, event: Event) PerCallListenerDecision {
            const p: *@This() = @ptrCast(@alignCast(raw.?));
            p.local_count += 1;
            p.saw_order = p.saw_order and p.first_count == p.second_count and p.last_kind == @as(?agent.EventKind, event.kind);
            if (!p.stop_now) return .continue_receiving;
            p.stop_position = p.second_count;
            if (p.session.promptInputWithListenerControl(.{ .text = "must not reenter" }, .{ .receive = noNestedEvents })) |reply| {
                var unexpected = reply;
                unexpected.deinit(t.allocator);
            } else |err| {
                p.reentry_denied = err == error.AgentBusy;
            }
            return .stop_receiving;
        }

        fn noNestedEvents(_: ?*anyopaque, _: Event) PerCallListenerDecision {
            return .stop_receiving;
        }

        fn legacy(raw: ?*anyopaque, event: Event) void {
            const p: *@This() = @ptrCast(@alignCast(raw.?));
            p.legacy_count += 1;
            p.saw_order = p.saw_order and p.first_count == p.second_count and p.last_kind == @as(?agent.EventKind, event.kind);
        }
    };

    var mock = try ai.mock.MockModel.loadFromJson(a,
        \\[{"content":"first completed"},{"content":"second completed"},{"content":"legacy completed"}]
    );
    defer mock.deinit(a);
    var s = try createAgentSession(a, t.io, .{ .client = mock.client(), .stream = false });
    defer s.deinit();
    var p = LocalControlProbe{ .session = &s };
    const first = try s.subscribe(.{ .context = &p, .receive = LocalControlProbe.first });
    const second = try s.subscribe(.{ .context = &p, .receive = LocalControlProbe.second });
    const once = PerCallListener{ .context = &p, .receive = LocalControlProbe.controlled };

    var stopped = try s.promptInputWithListenerControl(.{ .text = "locally mute after the first event" }, once);
    defer stopped.deinit(a);
    try t.expectEqualStrings("first completed", stopped.final_text);
    try t.expectEqual(@as(usize, 1), p.local_count);
    try t.expect(p.stop_position > 0 and p.second_count > p.stop_position and p.reentry_denied and p.saw_order);
    try t.expect(!s.state().running);

    p.stop_now = false;
    const registered_before_next = p.second_count;
    const local_before_next = p.local_count;
    var next = try s.promptInputWithListenerControl(.{ .text = "a fresh local listener slot" }, once);
    defer next.deinit(a);
    try t.expectEqualStrings("second completed", next.final_text);
    try t.expect(p.local_count > local_before_next);
    try t.expectEqual(p.second_count - registered_before_next, p.local_count - local_before_next);

    const registered_before_legacy = p.second_count;
    const local_before_legacy = p.local_count;
    var ordinary = try s.prompt("unchanged listener", .{ .context = &p, .receive = LocalControlProbe.legacy });
    defer ordinary.deinit(a);
    try t.expectEqualStrings("legacy completed", ordinary.final_text);
    try t.expectEqual(local_before_legacy, p.local_count);
    try t.expect(p.legacy_count > 0 and p.saw_order);
    try t.expectEqual(p.second_count - registered_before_legacy, p.legacy_count);
    try t.expectEqual(p.first_count, p.second_count);
    try t.expectEqual(@as(usize, 3), mock.index);
    try t.expect(s.unsubscribe(first) and s.unsubscribe(second));
}

test "SDK schema inspection respects grant narrowing and the listener limit is recoverable" {
    const t = std.testing;
    var mock = try ai.mock.MockModel.loadFromJson(t.allocator, "[]");
    defer mock.deinit(t.allocator);
    var s = try createAgentSession(t.allocator, t.io, .{ .client = mock.client(), .tools = &.{ .ls, .grep } });
    defer s.deinit();
    try s.setActiveTools(&.{.ls});
    const schemas = try s.toolSchemasJson(t.allocator);
    defer t.allocator.free(schemas);
    const specs = try std.json.parseFromSlice(std.json.Value, t.allocator, schemas, .{});
    defer specs.deinit();
    try t.expectEqual(1, specs.value.array.items.len);
    try t.expect(s.getGrantedTools().contains(.grep) and !s.state().active_tools.contains(.grep));
    try t.expect(s.state().active_tools.contains(.ls));
    const listener = Listener{ .receive = struct {
        fn receive(_: ?*anyopaque, _: Event) void {}
    }.receive };
    var tokens: [64]Subscription = undefined;
    for (&tokens) |*key| key.* = try s.subscribe(listener);
    try t.expectError(error.TooManyListeners, s.subscribe(listener));
    try t.expect(s.unsubscribe(tokens[3]));
    const last = try s.subscribe(listener);
    try t.expect(tokens[3] != last and !s.unsubscribe(tokens[3]) and s.unsubscribe(last));
    try t.expectEqual(0, mock.index);
}

test "SDK initial read schemas remain inspectable without advertising them" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var s = try createAgentSession(a, t.io, .{ .client = mock.client(), .tools = &.{ .ls, .grep } });
    defer s.deinit();
    try s.setActiveTools(&.{.ls});
    const active = try s.toolSchemasJson(a);
    defer a.free(active);
    const granted = try s.grantedToolSchemasJson(a);
    defer a.free(granted);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, granted, .{});
    defer parsed.deinit();
    try t.expectEqual(2, parsed.value.array.items.len);
    var grep = false;
    var ls = false;
    for (parsed.value.array.items) |spec| {
        const descriptor = spec.object.get("function").?.object;
        const name = descriptor.get("name").?.string;
        try t.expect(descriptor.get("parameters").? == .object);
        if (std.mem.eql(u8, name, "grep")) grep = true else if (std.mem.eql(u8, name, "ls")) ls = true else return error.UnexpectedGrantedSchema;
    }
    try t.expect(grep and ls);
    const active_unchanged = try s.toolSchemasJson(a);
    defer a.free(active_unchanged);
    try t.expectEqualStrings(active, active_unchanged);
    try t.expectError(error.ToolNotGranted, s.setActiveTools(&.{.find}));
    try s.setActiveTools(&.{});
    const active_empty = try s.toolSchemasJson(a);
    defer a.free(active_empty);
    try t.expectEqualStrings("[]", active_empty);
    const granted_unchanged = try s.grantedToolSchemasJson(a);
    defer a.free(granted_unchanged);
    try t.expectEqualStrings(granted, granted_unchanged);
    try t.expectEqual(0, mock.index);
}

test "SDK initial scoped model factory owns choices before startup without binding a new active client" {
    const t = std.testing;
    const a = t.allocator;
    const ScopedFactoryObserver = struct {
        starts: usize = 0,
        stops: usize = 0,

        fn receive(raw: ?*anyopaque, event: NativeLifecycleEvent) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            switch (event.kind) {
                .session_start => self.starts += 1,
                .shutdown => self.stops += 1,
            }
        }
    };
    var incumbent = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer incumbent.deinit(a);
    var alternative = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer alternative.deinit(a);
    var watch: ScopedFactoryObserver = .{};
    const options: Options = .{
        .client = incumbent.client(),
        .id = "initial-scope-fixture",
        .provider = "existing",
        .api = "mock",
        .model = "starting-model",
        .tools = &.{.read},
        .native_extension = .{
            .id = "scope-factory",
            .manifest = "{\"id\":\"scope-factory\",\"version\":1,\"capability\":\"lifecycle\"}",
            .context = &watch,
            .receive = ScopedFactoryObserver.receive,
        },
    };
    var model_name = [_]u8{ 's', 'c', 'o', 'p', 'e', 'd', '-', 'a' };
    var levels = [_]ThinkingLevel{ .low, .high };
    const models = [_]Model{
        .{
            .client = alternative.client(),
            .provider = "registered",
            .api = "mock",
            .model = &model_name,
            .model_window = 4096,
            .thinking_level = "low",
            .declared_thinking_levels = &levels,
        },
        .{
            .client = incumbent.client(),
            .provider = "registered",
            .api = "mock",
            .model = "scoped-b",
        },
    };

    const final_scope_allocation = counted: {
        var counter = t.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
        var measured = try Scope.init(counter.allocator(), &models);
        defer measured.memory.deinit();
        try t.expect(counter.alloc_index != 0);
        break :counted counter.alloc_index - 1;
    };
    var last_copy_refusal = t.FailingAllocator.init(a, .{
        .fail_index = final_scope_allocation,
        .resize_fail_index = 0,
    });
    try t.expectError(error.OutOfMemory, createAgentSessionWithScopedModels(last_copy_refusal.allocator(), t.io, options, &models));
    try t.expect(last_copy_refusal.has_induced_failure);
    try t.expectEqual(final_scope_allocation, last_copy_refusal.alloc_index);
    try t.expectEqual(last_copy_refusal.allocated_bytes, last_copy_refusal.freed_bytes);
    try t.expectError(error.DuplicateModel, createAgentSessionWithScopedModels(a, t.io, options, &.{ models[0], models[0] }));
    try t.expect(watch.starts == 0 and watch.stops == 0);

    var invalid_owner = options;
    invalid_owner.cwd = "";
    var after_scope = t.FailingAllocator.init(a, .{});
    try t.expectError(error.InvalidWorkingDirectory, createAgentSessionWithScopedModels(after_scope.allocator(), t.io, invalid_owner, &models));
    try t.expect(after_scope.allocated_bytes != 0 and after_scope.allocated_bytes == after_scope.freed_bytes);
    try t.expect(watch.starts == 0 and watch.stops == 0);

    {
        var live = try createAgentSessionWithScopedModels(a, t.io, options, &models);
        defer live.deinit();
        try t.expect(watch.starts == 1 and watch.stops == 0);
        try t.expect(live.client.ptr == incumbent.client().ptr);
        try t.expectEqualStrings("starting-model", live.currentModel().?.model);
        try t.expectEqualStrings("off", live.state().thinking_level);
        try t.expect(live.getDeclaredThinkingLevels() == null and live.store.path == null);
        try t.expectEqual(@as(usize, 0), try live.getEntryCount());

        @memset(&model_name, 'x');
        levels[0] = .off;
        var choices = try live.snapshotScopedModels(a);
        defer choices.deinit();
        try t.expectEqual(@as(usize, 2), choices.rows.len);
        try t.expectEqualStrings("scoped-a", choices.rows[0].model);
        try t.expectEqualStrings("scoped-b", choices.rows[1].model);
        try t.expect(choices.rows[0].model.ptr != models[0].model.ptr);

        const selected = try live.selectScopedModelFromSnapshot(&choices, 0);
        try t.expectEqualStrings("scoped-a", selected.model);
        try t.expect(live.client.ptr == alternative.client().ptr);
        try t.expectEqualStrings("low", live.state().thinking_level);
        try t.expectEqualSlices(ThinkingLevel, &.{ .low, .high }, live.getDeclaredThinkingLevels().?);
        try t.expectEqual(@as(?usize, 4096), live.config.compaction.model_window);
        try t.expect(live.getGrantedTools().contains(.read) and live.getActiveTools().contains(.read));
        try t.expectEqual(@as(usize, 1), live.getGrantedTools().count());
        try t.expect(watch.starts == 1 and watch.stops == 0);
    }
    try t.expect(watch.starts == 1 and watch.stops == 1);

    var empty_options = options;
    empty_options.native_extension = null;
    var empty = try createAgentSessionWithScopedModels(a, t.io, empty_options, &.{});
    defer empty.deinit();
    try t.expectEqualStrings("starting-model", empty.currentModel().?.model);
    try t.expectError(error.NoScopedModels, empty.snapshotScopedModels(a));
    try t.expect(incumbent.index == 0 and alternative.index == 0);
}

test "SDK scoped clients are copied atomically and cycle without requests or widening tools" {
    const t = std.testing;
    const a = t.allocator;
    var left = try ai.mock.MockModel.loadFromJson(a,
        \\[{"content":"one","expect":{"tools":["read"],"message_count":2}}]
    );
    defer left.deinit(a);
    var right = try ai.mock.MockModel.loadFromJson(a,
        \\[{"content":"two","expect":{"tools":["read"],"message_count":4,"continuations":0}}]
    );
    defer right.deinit(a);
    var s = try createAgentSession(a, t.io, .{ .client = left.client(), .tools = &.{.read} });
    defer s.deinit();
    try t.expect(try s.cycleModel(.next) == null);
    var name = "left".*;
    var tiers = [_]ai.pricing.Tier{.{ .inputTokensAbove = 50, .input = 1, .output = 1 }};
    const first = Model{ .client = left.client(), .provider = "test", .api = "mock", .model = &name };
    const second = Model{
        .client = right.client(),
        .provider = "test",
        .api = "mock",
        .model = "right",
        .cost = .{ .input = 4, .output = 5, .tiers = &tiers },
        .model_window = 8192,
    };
    try s.setScopedModels(&.{ first, second });
    try t.expect(s.currentModel() == null);
    name[0] = 'x';
    tiers[0].input = -1;
    try t.expectEqualStrings("left", s.getScopedModels()[0].model);
    try t.expectError(error.DuplicateModel, s.setScopedModels(&.{ first, first }));
    try t.expectError(error.InvalidModelCost, s.setScopedModels(&.{second}));
    try t.expectEqual(2, s.getScopedModels().len);
    try t.expectEqualStrings("right", (try s.cycleModel(.previous)).?.model);
    try t.expectEqualStrings("left", (try s.cycleModel(.next)).?.model);
    try t.expectEqual(0, left.index + right.index);
    var reply = try s.prompt("hello", null);
    defer reply.deinit(a);
    try t.expectEqualStrings("right", (try s.cycleModel(.previous)).?.model);
    try s.setScopedModels(&.{});
    try t.expectEqual(0, s.getScopedModels().len);
    try t.expectEqualStrings("right", s.currentModel().?.model);
    try t.expectEqual(8192, (try s.contextUsage()).contextWindow.?);
    try t.expect(try s.cycleModel(.next) == null);
    var next = try s.prompt("again", null);
    defer next.deinit(a);
    try t.expectEqualStrings("two", next.final_text);
    try t.expectEqual(1, left.index);
    try t.expectEqual(1, right.index);
    var report = try s.modelStats(a);
    defer report.deinit();
    try t.expectEqual(2, report.groups.len);
    try t.expectEqualStrings("left", report.groups[0].model.?);
    try t.expectEqualStrings("right", report.groups[1].model.?);
    try t.expect(!report.groups[0].totals.usageComplete);
    try t.expect(report.groups[1].totals.cost == .null);
}

test "SDK owned model choices refuse stale and foreign scope generations" {
    const t = std.testing;
    const a = t.allocator;
    var original = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer original.deinit(a);
    var replacement = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer replacement.deinit(a);

    var live = try createAgentSession(a, t.io, .{
        .client = original.client(),
        .id = "fixture-scope-choice-live",
        .tools = &.{ .ls, .read },
    });
    defer live.deinit();
    try live.setActiveTools(&.{.ls});
    var other = try createAgentSession(a, t.io, .{
        .client = replacement.client(),
        .id = "fixture-scope-choice-other",
    });
    defer other.deinit();

    const first: Model = .{
        .client = original.client(),
        .provider = "fictional",
        .model = "shared",
        .api = "mock-scope",
        .model_window = 4096,
        .thinking_level = "low",
    };
    const neighbor: Model = .{
        .client = original.client(),
        .provider = "fictional",
        .model = "neighbor",
        .api = "mock-scope",
    };
    var revised = first;
    revised.client = replacement.client();
    revised.model_window = 8192;
    revised.thinking_level = "high";

    try t.expectError(error.NoScopedModels, live.snapshotScopedModels(a));
    try live.setScopedModels(&.{ neighbor, first });
    try other.setScopedModels(&.{ neighbor, first });
    var captured = try live.snapshotScopedModels(a);
    defer captured.deinit();
    try t.expectEqual(@as(usize, 2), captured.rows.len);
    try t.expect(neighbor.identity().eql(captured.rows[0]));
    try t.expect(first.identity().eql(captured.rows[1]));
    try t.expect(captured.rows[1].model.ptr != live.getScopedModels()[1].model.ptr);

    try t.expectError(error.StaleScopedModelSnapshot, other.selectScopedModelFromSnapshot(&captured, 1));
    try t.expect(other.client.ptr == replacement.client().ptr);
    try t.expectError(error.DuplicateModel, live.setScopedModels(&.{ revised, revised }));
    try t.expect(first.identity().eql(try live.selectScopedModelFromSnapshot(&captured, 1)));
    try t.expect(live.client.ptr == original.client().ptr);
    try t.expectEqualStrings("low", live.state().thinking_level);

    const stored = &live.store.session;
    const tip = try stored.append(.{
        .id = "",
        .parent_id = null,
        .role = "assistant",
        .content = "",
        .continuation = "fictional owned marker",
    });
    const marker = stored.entry(tip).?.continuation.?.ptr;
    stored.dirty = false;
    try live.setScopedModels(&.{ neighbor, revised });
    try t.expect(first.identity().eql(captured.rows[1]));
    try t.expectError(error.StaleScopedModelSnapshot, live.selectScopedModelFromSnapshot(&captured, 1));
    try t.expect(live.client.ptr == original.client().ptr);
    try t.expect(stored.entry(tip).?.continuation.?.ptr == marker);

    var current = try live.snapshotScopedModels(a);
    defer current.deinit();
    try t.expectError(error.InvalidScopedModelRow, live.selectScopedModelFromSnapshot(&current, current.rows.len));
    {
        live.running = true;
        defer {
            live.running = false;
        }
        try t.expectError(error.AgentBusy, live.snapshotScopedModels(a));
        try t.expectError(error.AgentBusy, live.selectScopedModelFromSnapshot(&current, 1));
    }
    try live.queue.push(.followUp, "fictional pending", false);
    try t.expectError(error.PendingMessages, live.selectScopedModelFromSnapshot(&current, 1));
    try t.expectEqual(@as(usize, 1), live.pending());
    try live.clearQueue();
    try t.expect(stored.entry(tip).?.continuation.?.ptr == marker);

    try t.expect(revised.identity().eql(try live.selectScopedModelFromSnapshot(&current, 1)));
    try t.expect(live.client.ptr == replacement.client().ptr);
    try t.expectEqualStrings("high", live.state().thinking_level);
    try t.expectEqual(@as(?usize, 8192), live.config.compaction.model_window);
    try t.expect(stored.entry(tip).?.continuation == null);
    try t.expectEqualStrings(tip, live.state().active_leaf.?);
    try t.expect(live.store.path == null and !stored.dirty);
    try t.expectEqual(@as(usize, 2), live.getGrantedTools().count());
    try t.expectEqual(@as(usize, 1), live.getActiveTools().count());
    try t.expect(live.getActiveTools().contains(.ls));

    try live.setScopedModels(&.{});
    try t.expectError(error.NoScopedModels, live.snapshotScopedModels(a));
    try t.expectError(error.StaleScopedModelSnapshot, live.selectScopedModelFromSnapshot(&current, 1));
    try live.setScopedModels(&.{ neighbor, revised });
    try t.expectError(error.StaleScopedModelSnapshot, live.selectScopedModelFromSnapshot(&current, 1));
    try t.expectEqual(@as(usize, 0), original.index);
    try t.expectEqual(@as(usize, 0), replacement.index);

    const last = std.math.maxInt(u64) - 1;
    var near: ScopeStampIssuer = .{ .next = std.atomic.Value(u64).init(last) };
    try t.expectEqual(@as(u64, last), @intFromEnum(near.issue().?));
    try t.expect(near.issue() == null);
    try t.expect(near.issue() == null);
}

test "SDK selects the exact registered client tuple without widening model or tool scope" {
    const t = std.testing;
    const a = t.allocator;
    const Busy = struct {
        owner: *AgentSession,
        attempted: bool = false,
        blocked: bool = false,

        fn receive(raw: ?*anyopaque, event: Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (event.kind != .user or self.attempted) return;
            self.attempted = true;
            _ = self.owner.selectScopedModel(.{ .provider = "alpha", .api = "mock-a", .model = "shared" }) catch |err| {
                self.blocked = err == error.AgentBusy;
                return;
            };
        }
    };
    var initial = try ai.mock.MockModel.loadFromJson(a,
        \\[{"content":"fictional unscoped reply","usage":{"input":1,"output":1},"expect":{"tools":["ls"]}}]
    );
    defer initial.deinit(a);
    var target = try ai.mock.MockModel.loadFromJson(a,
        \\[{"content":"fictional scoped reply","usage":{"input":2,"output":3},
        \\  "expect":{"continuations":0,"tools":["ls"],"system_contains":"Thinking level: low."}}]
    );
    defer target.deinit(a);
    var neighbour = try ai.mock.MockModel.loadFromJson(a,
        \\[{"content":"must not select a neighboring identity"}]
    );
    defer neighbour.deinit(a);
    var session = try createAgentSession(a, t.io, .{
        .client = initial.client(),
        .provider = "alpha",
        .api = "mock-b",
        .model = "shared",
        .stream = false,
        .tools = &.{ .ls, .read },
        .thinking_level = "high",
    });
    defer session.deinit();
    try session.setActiveTools(&.{.ls});
    const wanted: ModelIdentity = .{ .provider = "alpha", .api = "mock-b", .model = "shared" };
    try t.expectError(error.NoScopedModels, session.selectScopedModel(wanted));
    var first = try session.prompt("before explicit registration", null);
    defer first.deinit(a);
    try t.expectEqualStrings("fictional unscoped reply", first.final_text);
    session.store.session.entries.items[1].continuation = try a.dupe(u8, "fictional opaque continuation");

    var selected_id = "shared".*;
    var selected_api = "mock-b".*;
    var selections = [_]ThinkingLevel{ .low, .high };
    const left: Model = .{ .client = neighbour.client(), .provider = "alpha", .api = "mock-a", .model = "shared" };
    const right: Model = .{ .client = neighbour.client(), .provider = "beta", .api = "mock-b", .model = "shared" };
    const middle: Model = .{
        .client = target.client(),
        .provider = "alpha",
        .api = &selected_api,
        .model = &selected_id,
        .cost = .{ .input = 4, .output = 5 },
        .model_window = 4096,
        .thinking_level = "low",
        .declared_thinking_levels = &selections,
    };
    try session.setScopedModels(&.{ left, middle, right });
    @memset(&selected_id, 'x');
    @memset(&selected_api, 'x');
    selections[0] = .off;
    for ([_]ModelIdentity{
        .{ .provider = "ALPHA", .api = "mock-b", .model = "shared" },
        .{ .provider = "beta", .api = "mock-a", .model = "shared" },
        .{ .provider = "alpha", .api = "mock-b", .model = "shared:high" },
        .{ .provider = "alpha", .api = "mock-b", .model = "alpha/shared" },
    }) |refused| try t.expectError(error.UnknownScopedModel, session.selectScopedModel(refused));
    try t.expect(wanted.eql(session.currentModel().?));
    try t.expectEqualStrings("high", session.state().thinking_level);
    try t.expect(session.store.session.entries.items[1].continuation != null);
    try t.expectEqual(@as(usize, 0), target.index + neighbour.index);

    const active = try session.selectScopedModel(wanted);
    try t.expect(active.eql(wanted));
    try t.expect(session.store.session.entries.items[1].continuation == null);
    try t.expectEqualStrings("low", session.state().thinking_level);
    try t.expectEqual(@as(?usize, 4096), (try session.contextUsage()).contextWindow);
    try t.expectEqualSlices(ThinkingLevel, &.{ .low, .high }, session.getDeclaredThinkingLevels().?);
    try t.expectEqual(@as(usize, 0), target.index + neighbour.index);
    try t.expectEqual(@as(usize, 2), session.getGrantedTools().count());
    try t.expectEqual(@as(usize, 1), session.getActiveTools().count());
    try t.expect(session.getActiveTools().contains(.ls));

    var busy: Busy = .{ .owner = &session };
    var second = try session.prompt("after exact registered selection", .{ .context = &busy, .receive = Busy.receive });
    defer second.deinit(a);
    try t.expect(busy.attempted and busy.blocked);
    try t.expectEqualStrings("fictional scoped reply", second.final_text);
    try t.expectEqual(@as(usize, 1), initial.index);
    try t.expectEqual(@as(usize, 1), target.index);
    try t.expectEqual(@as(usize, 0), neighbour.index);
    try session.setScopedModels(&.{});
    try t.expectError(error.NoScopedModels, session.selectScopedModel(wanted));
    try t.expect(active.eql(session.currentModel().?));
    try t.expectEqualSlices(ThinkingLevel, &.{ .low, .high }, session.getDeclaredThinkingLevels().?);
    var history = try session.getMessages(a);
    defer history.deinit();
    try t.expectEqual(@as(usize, 4), history.entries.len);
    try t.expectEqual(@as(u64, 1), history.entries[1].usage.?.input);
    try t.expectEqual(@as(u64, 1), history.entries[1].usage.?.output);
    try t.expect(history.entries[1].usage.?.cost == null);
    const charge = history.entries[3].usage.?.cost.?;
    try t.expectEqual(.local, charge.estimateSource.?);
    try t.expectApproxEqAbs(@as(f64, 23e-6), charge.total, 1e-12);
}

test "explicit replacement evicts opaque continuation data even for identical model names" {
    const t = std.testing;
    const a = t.allocator;
    var first = try ai.mock.MockModel.loadFromJson(a,
        \\[{"content":"before"}]
    );
    defer first.deinit(a);
    var other = try ai.mock.MockModel.loadFromJson(a,
        \\[{"content":"after","expect":{"continuations":0,"message_count":4}}]
    );
    defer other.deinit(a);
    var s = try createAgentSession(a, t.io, .{ .client = first.client(), .provider = "test", .api = "mock", .model = "shared" });
    defer s.deinit();
    var before = try s.prompt("first", null);
    defer before.deinit(a);
    s.store.session.entries.items[1].continuation = try a.dupe(u8, "do-not-forward");
    const swap = Model{ .client = other.client(), .provider = "test", .api = "mock", .model = "shared" };
    try s.setScopedModels(&.{swap});
    try t.expect(try s.cycleModel(.next) == null);
    try t.expect(s.store.session.entries.items[1].continuation != null);
    try s.setModel(swap);
    try t.expect(s.store.session.entries.items[1].continuation == null);
    var after = try s.prompt("second", null);
    defer after.deinit(a);
    try t.expectEqualStrings("after", after.final_text);
}

test "read tools use a copied, explicit home and a variant without granting writes" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "two words", .data = "in explicit home" });
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const home = buf[0..try tmp.dir.realPath(t.io, &buf)];
    var mock = try ai.mock.MockModel.loadFromJson(a,
        \\[{"expect":{"tools":["read"]},"tool_calls":[{"id":"x","name":"read","arguments":{"path":"~/two\u00a0words"}}]},
        \\ {"content":"found","expect":{"last_contains":"in explicit home","last_is_error":false}}]
    );
    defer mock.deinit(a);
    try t.expectError(error.InvalidHomeDirectory, createAgentSession(a, t.io, .{ .client = mock.client(), .tool_home = "." }));
    var session = try createAgentSession(a, t.io, .{ .client = mock.client(), .tools = &.{.read}, .tool_home = home });
    defer session.deinit();
    @memset(home, 'x');
    var answer = try session.prompt("read", null);
    defer answer.deinit(a);
    try t.expectEqualStrings("found", answer.final_text);
}

test "previewEdits is in-memory, exact by default and owns its result" {
    const a = std.testing.allocator;
    var source = "header\nﬁle / end\r\n".*;
    const edits = [_]Edit{.{ .oldText = "file", .newText = "first\nsecond" }};
    try std.testing.expectError(error.OldTextNotFound, previewEdits(a, &source, &edits, .{}));
    var preview = try previewEdits(a, &source, &edits, .{ .fuzzy = true });
    defer preview.deinit(a);
    try std.testing.expectEqualStrings("header\nﬁle / end\r\n", &source);
    @memset(&source, 0);
    try std.testing.expectEqualStrings("header\nfirst\r\nsecond / end\r\n", preview.content);
    try std.testing.expectEqualStrings("-2 ﬁle\n+2 first\n+3 second\n", preview.details.diff);
    try std.testing.expectEqual(2, preview.details.firstChangedLine);
    try std.testing.expect(!preview.details.truncated);
}

test "previewRead owns bytes and exposes a continuation without requiring a path or provider" {
    const t = std.testing;
    const a = t.allocator;
    var source = "skip\nheader\r\nλ\nend".*;
    var part: ReadPage = try previewRead(a, &source, .{ .offset = 2, .limit = 2 });
    defer part.deinit(a);
    var tail = try previewRead(a, &source, .{ .offset = part.nextOffset.? });
    defer tail.deinit(a);
    @memset(&source, 0);
    try t.expectEqualStrings("header\nλ", part.text());
    try t.expectEqualStrings("end", tail.text());
    try t.expectEqual(2, part.offset);
    try t.expectEqual(4, part.totalFileLines.?);
    try t.expectEqual(2, part.outputLines);
    try t.expectEqual("header\nλ".len, part.outputBytes);
    try t.expectEqual(4, part.nextOffset.?);
    try t.expect(part.truncation == null and tail.truncation == null and tail.nextOffset == null);
    try t.expectError(error.OffsetBeyondEndOfFile, previewRead(a, "x", .{ .offset = 2 }));
    try t.expectError(error.ExpectedPositiveLineNumber, previewRead(a, "x", .{ .limit = 0 }));
    try t.expectError(error.ExpectedUtf8Text, previewRead(a, "a\x00b", .{}));
}

test "read tool and in-memory page agree; callbacks receive counts without storing metadata" {
    const t = std.testing;
    const a = t.allocator;
    const Observer = struct {
        event_count: usize = 0,
        read_info: ?ReadTruncation = null,

        fn receive(raw: ?*anyopaque, event: Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (event.read_truncation) |info| {
                std.debug.assert(event.kind == .tool_result and std.mem.eql(u8, event.tool_name, "read"));
                self.event_count += 1;
                self.read_info = info;
            }
        }
    };
    const data = "\xef\xbb\xbf" ++ "row\r\n" ** 2002 ++ "not-in-context";
    var page = try previewRead(a, data, .{});
    defer page.deinit(a);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "input", .data = data });
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const home = buf[0..try tmp.dir.realPath(t.io, &buf)];
    var mock = try ai.mock.MockModel.loadFromJson(a,
        \\[{"expect":{"tools":["read"]},"tool_calls":[{"id":"r","name":"read","arguments":{"path":"~/input"}}]},
        \\ {"content":"stop","expect":{"last_contains":"offset=2001","last_is_error":false}}]
    );
    defer mock.deinit(a);
    var session = try createAgentSession(a, t.io, .{ .client = mock.client(), .tools = &.{.read}, .tool_home = home });
    defer session.deinit();
    var observer = Observer{};
    var answer = try session.prompt("inspect", .{ .context = &observer, .receive = Observer.receive });
    defer answer.deinit(a);
    try t.expectEqual(1, observer.event_count);
    try t.expectEqualDeep(page.truncation, observer.read_info);
    try t.expectEqual(2001, page.nextOffset.?);
    try t.expectEqual(2003, page.totalFileLines.?);
    var history = try session.getMessages(a);
    defer history.deinit();
    try t.expectEqual(4, history.entries.len);
    try t.expectEqualStrings(page.content, history.entries[2].content);
    try t.expect(std.mem.indexOf(u8, page.content, "not-in-context") == null);
}

test "direct children fit final owned history without a temporary pointer vector" {
    const t = std.testing;
    const a = t.allocator;
    const Reference = struct {
        fn measure(backing: *std.heap.FixedBufferAllocator, tree: *const agent.Session, selected: []const *const agent.SessionEntry) !usize {
            var memory = std.heap.ArenaAllocator.init(backing.allocator());
            defer memory.deinit();
            const owned = memory.allocator();
            const rows = try owned.alloc(History.Entry, selected.len);
            const first_extent = backing.end_index;
            for (rows, selected) |*row, entry| row.* = try History.Entry.from(owned, entry);
            _ = try owned.dupe(u8, tree.id);
            _ = try owned.dupe(u8, tree.name);
            _ = try copied(owned, tree.lastEntryId());
            try t.expectEqual(first_extent, backing.end_index);
            return backing.end_index;
        }
    };

    var storage: [4096]u8 align(64) = undefined;
    var result_backing: std.heap.FixedBufferAllocator = undefined;
    var result = blk: {
        var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
        defer mock.deinit(a);
        var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "kids" });
        defer live.deinit();
        const tree = &live.store.session;
        const root = try tree.appendMessage(null, "user", "root", null, null);
        const first = try tree.append(.{
            .id = "",
            .parent_id = root,
            .role = "assistant",
            .content = "x",
            .continuation = "fictional private continuation",
        });
        _ = try tree.appendMessage(null, "user", "other root", null, null);
        const active = try tree.appendMessage(first, "user", "grandchild", null, null);
        const second = try tree.appendMessage(root, "assistant", "y", null, null);
        try tree.setTip(active);
        try tree.setName("fixed");
        try tree.setLabel(first, "one", null);
        try t.expect(tree.entry(first).?.continuation != null and !@hasField(History.Entry, "continuation"));

        var roots = try live.getChildren(a, null);
        defer roots.deinit();
        try t.expectEqual(@as(usize, 2), roots.entries.len);
        try t.expectEqualStrings("m1", roots.entries[0].id);
        try t.expectEqualStrings("m3", roots.entries[1].id);
        var empty = try live.getChildren(a, active);
        defer empty.deinit();
        try t.expectEqual(@as(usize, 0), empty.entries.len);
        var no_allocation = t.FailingAllocator.init(a, .{ .fail_index = 0 });
        try t.expectError(error.UnknownEntry, live.getChildren(no_allocation.allocator(), "missing"));
        try t.expect(!no_allocation.has_induced_failure);

        // Calibrate only the final owned rows and footer, in physical order.
        const selected = [_]*const agent.SessionEntry{ tree.entry(first).?, tree.entry(second).? };
        var calibration = std.heap.FixedBufferAllocator.init(&storage);
        const limit = try Reference.measure(&calibration, tree, &selected);
        {
            var crowded = std.heap.FixedBufferAllocator.init(storage[0..limit]);
            const caller = crowded.allocator();
            var old_children: std.ArrayList(*const agent.SessionEntry) = .empty;
            defer old_children.deinit(caller);
            for (selected) |entry| try old_children.append(caller, entry);
            try t.expect(crowded.end_index > 0);
            try t.expectError(error.OutOfMemory, Reference.measure(&crowded, tree, old_children.items));
        }

        result_backing = std.heap.FixedBufferAllocator.init(storage[0..limit]);
        var owned = try live.getChildren(result_backing.allocator(), root);
        errdefer owned.deinit();
        try t.expectEqual(limit, result_backing.end_index);
        try t.expectEqualStrings(active, live.state().active_leaf.?);
        try t.expect(live.store.path == null and mock.index == 0);
        for (owned.entries, selected) |row, origin| {
            try t.expect(row.id.ptr != origin.id.ptr and row.content.ptr != origin.content.ptr);
        }
        break :blk owned;
    };
    defer result.deinit();
    try t.expectEqualStrings("kids", result.session_id);
    try t.expectEqualStrings("fixed", result.name);
    try t.expectEqualStrings("m4", result.leaf.?);
    try t.expectEqual(@as(usize, 2), result.entries.len);
    try t.expectEqualStrings("m2", result.entries[0].id);
    try t.expectEqualStrings("m1", result.entries[0].parent_id.?);
    try t.expectEqualStrings("x", result.entries[0].content);
    try t.expectEqualStrings("one", result.entries[0].label.?);
    try t.expectEqualStrings("m5", result.entries[1].id);
    try t.expectEqualStrings("m1", result.entries[1].parent_id.?);
    try t.expectEqualStrings("y", result.entries[1].content);
}

test "SDK raw entry structure owns one original ancestry through compaction and edits" {
    const t = std.testing;
    const a = t.allocator;
    const extension =
        \\{"type":"future_opaque_kind","id":"other-branch","parentId":"a","data":"fictional opaque data"}
        \\{"type":"thinking_level_change","id":"level","parentId":"k","thinkingLevel":"low"}
        \\{"type":"model_change","id":"model","parentId":"level","provider":"fictional","modelId":"model"}
        \\{"type":"usage","id":"receipt","parentId":"model","usage":{"input":1}}
        \\{"type":"branch_summary","id":"branch-summary","parentId":"receipt","summary":"branch recap"}
        \\{"type":"label","id":"bookmark","parentId":"branch-summary","targetId":"b","label":"fictional label"}
        \\{"type":"session_info","id":"title","parentId":"bookmark","name":"fictional title"}
    ;
    const archive = projection_fixture ++ "\n" ++ extension;
    const raw_ids = [_][]const u8{
        "a",     "b",     "c",       "d",              "e",        "f",     "g", "h", "i", "j", "k",
        "level", "model", "receipt", "branch-summary", "bookmark", "title",
    };
    const tags = [_]ArchiveEntryStructure.Kind{
        .message,               .message,      .message, .custom,         .compaction, .message,      .compaction, .context_edit, .context_edit, .custom_message, .context_edit,
        .thinking_level_change, .model_change, .usage,   .branch_summary, .label,      .session_info,
    };

    var owned = capture: {
        const mutable_bytes = try a.dupe(u8, archive);
        defer a.free(mutable_bytes);
        var selector = [_]u8{'h'};
        var selected = (try inspectJsonlEntryStructure(a, mutable_bytes, .{ .ancestry = &selector })) orelse return error.MissingStructureFixture;
        errdefer selected.deinit();
        const active = (try inspectJsonlEntryStructure(a, mutable_bytes, .active)) orelse return error.MissingStructureFixture;
        @memset(mutable_bytes, 'x');
        @memset(&selector, 'x');
        break :capture .{ .active = active, .selected = selected };
    };
    defer owned.active.deinit();
    defer owned.selected.deinit();

    try t.expectEqual(raw_ids.len, owned.active.rows.len);
    try t.expectEqual(@as(usize, 8), owned.selected.rows.len);
    try t.expectEqualDeep(@as([]const ArchiveEntryStructure.Row, owned.active.rows[0..8]), owned.selected.rows);
    for (owned.active.rows, raw_ids, tags, 0..) |row, id, tag, i| {
        try t.expectEqualStrings(id, row.entry_id);
        try t.expectEqual(tag, row.kind);
        if (i == 0) {
            try t.expect(row.parent_id == null);
        } else {
            try t.expectEqualStrings(raw_ids[i - 1], row.parent_id.?);
        }
    }

    const shape_only = try std.json.Stringify.valueAlloc(a, owned.active.rows, .{});
    defer a.free(shape_only);
    for ([_][]const u8{ "sibling", "other-branch", "forgotten", "superseded", "branch recap", "fictional title" }) |omitted|
        try t.expect(std.mem.indexOf(u8, shape_only, omitted) == null);

    // The projected reader really prunes a/c/e/j, advances g, and edits b.
    // Neither the original parent links nor the selected raw tip did that.
    var projected = try inspectPiProjection(a, archive, null);
    defer projected.deinit();
    try t.expectEqualStrings("title", projected.context.selected_leaf.?);
    try t.expectEqualStrings("branch-summary", projected.history.leaf.?);
    const projected_ids = [_][]const u8{ "g", "b", "f", "branch-summary" };
    try t.expectEqual(projected_ids.len, projected.history.entries.len);
    for (projected.history.entries, projected_ids) |row, id| try t.expectEqualStrings(id, row.id);
    try t.expectEqualStrings("edited", projected.history.entries[1].content);
    try t.expectError(error.UnknownEntry, inspectPiProjection(a, archive, "absent"));

    var sibling = (try inspectJsonlEntryStructure(a, archive, .{ .ancestry = "sibling" })) orelse return error.MissingStructureFixture;
    defer sibling.deinit();
    try t.expectEqual(@as(usize, 2), sibling.rows.len);
    try t.expectEqualStrings("a", sibling.rows[1].parent_id.?);
    try t.expectEqualStrings("sibling", sibling.rows[1].entry_id);
    var future = (try inspectJsonlEntryStructure(a, archive, .{ .ancestry = "other-branch" })) orelse return error.MissingStructureFixture;
    defer future.deinit();
    try t.expectEqual(@as(usize, 2), future.rows.len);
    try t.expectEqual(.other, future.rows[1].kind);
    try t.expectEqualStrings("a", future.rows[1].parent_id.?);
    try t.expectEqualStrings("other-branch", future.rows[1].entry_id);
    for ([_][]const u8{ "absent", "" }) |missing_id| {
        if (try inspectJsonlEntryStructure(a, archive, .{ .ancestry = missing_id })) |unexpected_value| {
            var unexpected = unexpected_value;
            defer unexpected.deinit();
            return error.ExpectedMissingStructureFixture;
        }
    }

    const native =
        \\{"type":"header","id":"native-structure","cwd":".","tipId":{"emptyRoot":true}}
        \\{"type":"message","id":"held","parentId":null,"role":"user","content":"held native data"}
    ;
    var empty = (try inspectJsonlEntryStructure(a, native, .active)) orelse return error.MissingStructureFixture;
    defer empty.deinit();
    try t.expectEqual(@as(usize, 0), empty.rows.len);
    var native_selected = (try inspectJsonlEntryStructure(a, native, .{ .ancestry = "held" })) orelse return error.MissingStructureFixture;
    defer native_selected.deinit();
    try t.expectEqual(@as(usize, 1), native_selected.rows.len);
    try t.expectEqualStrings("held", native_selected.rows[0].entry_id);
    try t.expect(native_selected.rows[0].parent_id == null);
    try t.expectEqual(.message, native_selected.rows[0].kind);

    // Even an earlier or missing selection does not bypass validation of
    // later supplied rows. Only the selected output is withheld or returned.
    const head = "{\"type\":\"session\",\"version\":3,\"id\":\"bad-structure\",\"cwd\":\".\"}\n";
    const first_node = "{\"type\":\"message\",\"id\":\"first\",\"parentId\":null}\n";
    const bad_parent = "{\"type\":\"message\",\"id\":\"later\",\"parentId\":\"missing-parent\"}";
    const missing_parent = "{\"type\":\"message\",\"id\":\"later\"}";
    try t.expectError(error.InvalidSession, inspectJsonlEntryStructure(a, head ++ first_node ++ bad_parent, .{ .ancestry = "first" }));
    try t.expectError(error.InvalidSession, inspectJsonlEntryStructure(a, head ++ first_node ++ missing_parent, .{ .ancestry = "absent" }));
    try t.expectError(error.InvalidSession, inspectJsonlEntryStructure(a, head ++ first_node ++ first_node, .active));
    const deep = "{\"type\":\"custom\",\"id\":\"later\",\"parentId\":\"first\",\"data\":" ++ ("[" ** 97) ++ "0" ++ ("]" ** 97) ++ "}";
    try t.expectError(error.JsonTooDeep, inspectJsonlEntryStructure(a, head ++ first_node ++ deep, .{ .ancestry = "first" }));

    const RawAncestrySweep = struct {
        fn check(allocator: Allocator) !void {
            var captured = (try inspectJsonlEntryStructure(allocator, archive, .active)) orelse return error.MissingStructureFixture;
            defer captured.deinit();
            try std.testing.expectEqual(raw_ids.len, captured.rows.len);
        }
    };
    try t.checkAllAllocationFailures(a, RawAncestrySweep.check, .{});
}

test "embedded entry inspection follows side branches without changing the active leaf" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a,
        \\[{"content":"root reply"},{"content":"old reply"},{"content":"new reply","expect":{"roles":["system","user","assistant","user"]}}]
    );
    defer mock.deinit(a);
    var session = try createAgentSession(a, t.io, .{ .client = mock.client() });
    defer session.deinit();
    try t.expectEqual(0, try session.getEntryCount());
    try t.expect(try session.getLeafEntry(a) == null);
    for ([_][]const u8{ "root", "old", "new" }, 0..) |prompt_text, i| {
        if (i == 2) try session.selectLeaf("m2");
        var answer = try session.prompt(prompt_text, null);
        defer answer.deinit(a);
    }
    try session.label("m3", "draft λ");
    try t.expectEqual(6, try session.getEntryCount());
    try t.expect(try session.getEntry(a, "missing") == null);
    try t.expect(try session.getLabel(a, "missing") == null);
    try t.expectError(error.UnknownEntry, session.getEntriesSince(a, "missing"));
    try t.expectError(error.UnknownEntry, session.getBranch(a, "missing"));
    try t.expectError(error.UnknownEntry, session.getChildren(a, "missing"));
    var roots = try session.getChildren(a, null);
    defer roots.deinit();
    try t.expectEqual(1, roots.entries.len);
    try t.expectEqualStrings("m1", roots.entries[0].id);
    var options = try session.getChildren(a, "m2");
    defer options.deinit();
    var old = try session.getBranch(a, "m4");
    defer old.deinit();
    var leaf = (try session.getLeafEntry(a)).?;
    defer leaf.deinit();
    var chosen = (try session.getEntry(a, "m3")).?;
    defer chosen.deinit();
    const name = (try session.getLabel(a, "m3")).?;
    defer a.free(name);
    var newer = try session.getEntriesSince(a, "m3");
    defer newer.deinit();
    var empty = try session.getEntriesSince(a, "m6");
    defer empty.deinit();
    try t.expectEqual(0, empty.entries.len);
    try t.expectEqualStrings("m6", session.state().active_leaf.?);
    try session.label("m3", null);
    try t.expect(try session.getLabel(a, "m3") == null);
    try session.newSession();
    try t.expectEqual(0, try session.getEntryCount());
    try t.expectEqualStrings("draft λ", name);
    try t.expectEqualStrings("draft λ", chosen.entry.label.?);
    try t.expectEqualStrings("m6", leaf.entry.id);
    try t.expectEqualStrings("new reply", leaf.entry.content);
    try t.expectEqual(2, options.entries.len);
    try t.expectEqualStrings("old", options.entries[0].content);
    try t.expectEqualStrings("new", options.entries[1].content);
    try t.expectEqualStrings("m6", old.leaf.?);
    try t.expectEqual(4, old.entries.len);
    try t.expectEqualStrings("old reply", old.entries[3].content);
    try t.expectEqual(3, newer.entries.len);
    for (newer.entries, [_][]const u8{ "m4", "m5", "m6" }) |row, expected| try t.expectEqualStrings(expected, row.id);
}

test "an explicit branch fits final owned history without retaining an ancestry vector" {
    const t = std.testing;
    const a = t.allocator;
    const Reference = struct {
        fn measure(backing: *std.heap.FixedBufferAllocator, tree: *const agent.Session, expected: []const *const agent.SessionEntry) !usize {
            var arena = std.heap.ArenaAllocator.init(backing.allocator());
            defer arena.deinit();
            const allocator = arena.allocator();
            const rows = try allocator.alloc(History.Entry, expected.len);
            const first_extent = backing.end_index;
            for (rows, expected) |*row, source| row.* = try History.Entry.from(allocator, source);
            _ = try allocator.dupe(u8, tree.id);
            _ = try allocator.dupe(u8, tree.name);
            _ = try copied(allocator, tree.lastEntryId());
            try t.expectEqual(first_extent, backing.end_index);
            return backing.end_index;
        }
    };

    var storage: [4096]u8 align(64) = undefined;
    var output_backing: std.heap.FixedBufferAllocator = undefined;
    var history = capture: {
        var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
        defer mock.deinit(a);
        var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "branch-owner" });
        defer live.deinit();
        const tree = &live.store.session;
        const root_id = try tree.appendMessage(null, "user", "root", null, null);
        const old_answer = try tree.append(.{
            .id = "",
            .parent_id = root_id,
            .role = "assistant",
            .content = "old answer",
            .continuation = "fictional private continuation",
        });
        const selected_tip = try tree.appendMessage(old_answer, "user", "old follow-up", null, null);
        const active_tip = try tree.appendMessage(root_id, "assistant", "current sibling", null, null);
        try tree.setName("held branch");
        try tree.setLabel(old_answer, "bookmark", null);
        try t.expect(tree.entry(old_answer).?.continuation != null and !@hasField(History.Entry, "continuation"));

        var active_history = try live.getBranch(a, null);
        defer active_history.deinit();
        try t.expectEqual(@as(usize, 2), active_history.entries.len);
        try t.expectEqualStrings(active_tip, active_history.entries[1].id);
        var fail_first = t.FailingAllocator.init(a, .{ .fail_index = 0 });
        try t.expectError(error.UnknownEntry, live.getBranch(fail_first.allocator(), "missing"));
        try t.expect(!fail_first.has_induced_failure);
        {
            // Only this synthetic owner is deliberately corrupted; restore
            // its original parent before any further use or deinitialization.
            const first_row = &tree.entries.items[0];
            const original_parent = first_row.parent_id;
            defer first_row.parent_id = original_parent;
            first_row.parent_id = "missing";
            try t.expectError(error.InvalidSession, tree.branchEntriesAt(a, selected_tip));
            try t.expectError(error.InvalidSession, live.getBranch(a, selected_tip));
            first_row.parent_id = selected_tip;
            try t.expectError(error.InvalidSession, tree.branchEntriesAt(a, selected_tip));
            try t.expectError(error.InvalidSession, live.getBranch(a, selected_tip));
        }

        // Calibrate only the final owned rows and footer, not the candidate
        // or its branch scratch, at the same aligned backing address.
        const expected = [_]*const agent.SessionEntry{ tree.entry(root_id).?, tree.entry(old_answer).?, tree.entry(selected_tip).? };
        var calibration = std.heap.FixedBufferAllocator.init(&storage);
        const limit = try Reference.measure(&calibration, tree, &expected);
        {
            var crowded = std.heap.FixedBufferAllocator.init(storage[0..limit]);
            const allocator = crowded.allocator();
            const prior_branch = try tree.branchEntriesAt(allocator, selected_tip);
            defer allocator.free(prior_branch);
            try t.expectEqual(expected.len, prior_branch.len);
            for (prior_branch, expected) |actual, source| try t.expect(actual == source);
            try t.expect(crowded.end_index > 0);
            try t.expectError(error.OutOfMemory, Reference.measure(&crowded, tree, prior_branch));
        }

        output_backing = std.heap.FixedBufferAllocator.init(storage[0..limit]);
        var owned = try live.getBranch(output_backing.allocator(), selected_tip);
        errdefer owned.deinit();
        try t.expectEqual(limit, output_backing.end_index);
        try t.expectEqual(expected.len, owned.entries.len);
        for (owned.entries, expected) |row, source| {
            try t.expect(row.id.ptr != source.id.ptr and row.content.ptr != source.content.ptr);
        }
        try t.expectEqualStrings(active_tip, live.state().active_leaf.?);

        try live.store.resetLeaf(t.io);
        var empty = try live.getBranch(a, null);
        defer empty.deinit();
        try t.expect(empty.leaf == null and empty.entries.len == 0);
        try t.expectEqual(@as(usize, 4), try live.getEntryCount());
        try t.expect(live.store.path == null and mock.index == 0);
        break :capture owned;
    };
    defer history.deinit();

    try t.expectEqualStrings("branch-owner", history.session_id);
    try t.expectEqualStrings("held branch", history.name);
    // History's footer is the owner tip when it was captured, not the
    // explicitly requested branch's tip.
    try t.expectEqualStrings("m4", history.leaf.?);
    try t.expectEqual(@as(usize, 3), history.entries.len);
    try t.expectEqualStrings("m1", history.entries[0].id);
    try t.expect(history.entries[0].parent_id == null);
    try t.expectEqualStrings("root", history.entries[0].content);
    try t.expectEqualStrings("m2", history.entries[1].id);
    try t.expectEqualStrings("m1", history.entries[1].parent_id.?);
    try t.expectEqualStrings("old answer", history.entries[1].content);
    try t.expectEqualStrings("bookmark", history.entries[1].label.?);
    try t.expectEqualStrings("m3", history.entries[2].id);
    try t.expectEqualStrings("m2", history.entries[2].parent_id.?);
    try t.expectEqualStrings("old follow-up", history.entries[2].content);
}

test "incremental history copies no bytes from earlier large messages" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[{\"content\":\"unused\"}]");
    defer mock.deinit(a);
    var session = try createAgentSession(a, t.io, .{ .client = mock.client() });
    defer session.deinit();
    try session.sendCustomMessage(.{ .custom_type = "log", .content = "q" ** (52 * 1024), .display = false });
    try session.sendCustomMessage(.{ .custom_type = "log", .content = "after", .display = true });
    var buf: [16 * 1024]u8 = undefined;
    var bounded = std.heap.FixedBufferAllocator.init(&buf);
    var tail = try session.getEntriesSince(bounded.allocator(), "m1");
    defer tail.deinit();
    try t.expectEqual(1, tail.entries.len);
    try t.expectEqualStrings("after", tail.entries[0].content);
    try t.expectEqualStrings("m1", tail.entries[0].parent_id.?);
    try t.expectEqual(0, mock.index);
}

test "SDK Pi import keeps selected summary bookmarks in owned label and entry snapshots" {
    const t = std.testing;
    const a = t.allocator;
    const selected_archive =
        \\{"type":"session","version":3,"id":"bookmark-source","cwd":"source-metadata"}
        \\{"type":"message","id":"root","parentId":null,"message":{"role":"user","content":"fictional question"}}
        \\{"type":"compaction","id":"checkpoint","parentId":"root","firstKeptEntryId":"root","summary":"retained checkpoint"}
        \\{"type":"branch_summary","id":"branch-summary","parentId":"checkpoint","fromId":"root","summary":"retained branch note"}
        \\{"type":"message","id":"historical-shell","parentId":"branch-summary","message":{"role":"bashExecution","output":"inert historical output"}}
        \\{"type":"message","id":"picked","parentId":"historical-shell","message":{"role":"user","content":"selected leaf"}}
        \\{"type":"label","id":"checkpoint-label","parentId":"picked","targetId":"checkpoint","label":"checkpoint ★","timestamp":"2026-01-03T01:02:03.004Z"}
        \\{"type":"label","id":"branch-label","parentId":"checkpoint-label","targetId":"branch-summary","label":"branch λ","timestamp":"2026-01-03T01:02:04.005Z"}
        \\{"type":"label","id":"shell-label","parentId":"branch-label","targetId":"historical-shell","label":"shell label stays absent"}
        \\{"type":"branch_summary","id":"inactive-summary","parentId":"root","fromId":"root","summary":"not selected"}
        \\{"type":"label","id":"inactive-label","parentId":"inactive-summary","targetId":"inactive-summary","label":"inactive label stays absent"}
    ;
    const expected_rows = [_]struct { id: []const u8, label: []const u8, stamp: []const u8 }{
        .{ .id = "checkpoint", .label = "checkpoint ★", .stamp = "2026-01-03T01:02:03.004Z" },
        .{ .id = "branch-summary", .label = "branch λ", .stamp = "2026-01-03T01:02:04.005Z" },
    };
    const BookmarkRequestProbe = struct {
        fn unexpected(raw: *anyopaque) anyerror!ai.ModelResponse {
            const total: *usize = @ptrCast(@alignCast(raw));
            total.* += 1;
            return error.UnexpectedBookmarkModelCall;
        }

        fn refuseCompletion(raw: *anyopaque, _: Allocator, _: []const ai.ChatMessage, _: []const u8) anyerror!ai.ModelResponse {
            return unexpected(raw);
        }

        fn refuseStream(raw: *anyopaque, _: Allocator, _: []const ai.ChatMessage, _: []const u8, _: @import("ai/sse.zig").Sink) anyerror!ai.ModelResponse {
            return unexpected(raw);
        }
    };
    var request_attempts: usize = 0;
    var retained: struct { labels: [2][]u8, entries: [2]EntrySnapshot } = capture: {
        var live = try createAgentSession(a, t.io, .{
            .id = "bookmark-import-owner",
            .client = .{ .ptr = &request_attempts, .completeFn = BookmarkRequestProbe.refuseCompletion, .streamFn = BookmarkRequestProbe.refuseStream },
        });
        defer live.deinit();
        {
            const caller_bytes = try a.dupe(u8, selected_archive);
            defer a.free(caller_bytes);
            try live.importJsonl(caller_bytes, .{ .leaf = "picked" });
        }
        try t.expect(live.state().session_file == null);
        try t.expectEqualStrings("picked", live.state().active_leaf.?);

        var shell_snapshot = (try live.getEntry(a, "historical-shell")) orelse return error.MissingHistoricalShell;
        defer shell_snapshot.deinit();
        try t.expect(shell_snapshot.entry.kind == .summary and shell_snapshot.entry.label == null and shell_snapshot.entry.label_stamp == null);
        if (try live.getEntry(a, "inactive-summary")) |unexpected_entry| {
            var owned_unexpected = unexpected_entry;
            owned_unexpected.deinit();
            return error.UnexpectedInactiveSummary;
        }
        for ([_][]const u8{ "historical-shell", "inactive-summary" }) |absent_id| {
            if (try live.getLabel(a, absent_id)) |unexpected_label| {
                a.free(unexpected_label);
                return error.UnexpectedSummaryBookmark;
            }
        }

        const checkpoint_label = (try live.getLabel(a, expected_rows[0].id)) orelse return error.MissingCompactionBookmark;
        errdefer a.free(checkpoint_label);
        const branch_label = (try live.getLabel(a, expected_rows[1].id)) orelse return error.MissingBranchBookmark;
        errdefer a.free(branch_label);
        var checkpoint_snapshot = (try live.getEntry(a, expected_rows[0].id)) orelse return error.MissingCompactionBookmarkEntry;
        errdefer checkpoint_snapshot.deinit();
        const branch_snapshot = (try live.getEntry(a, expected_rows[1].id)) orelse return error.MissingBranchBookmarkEntry;
        break :capture .{ .labels = .{ checkpoint_label, branch_label }, .entries = .{ checkpoint_snapshot, branch_snapshot } };
    };
    defer {
        for (retained.labels) |label_bytes| a.free(label_bytes);
    }
    // The parsed owner and caller buffer are already gone. Check the entry
    // copies, then release them before reading the separate label buffers.
    {
        defer {
            for (&retained.entries) |*owned_entry| owned_entry.deinit();
        }
        for (retained.entries, expected_rows) |owned_entry, expected_row| {
            try t.expectEqual(.summary, owned_entry.entry.kind);
            try t.expectEqualStrings(expected_row.id, owned_entry.entry.id);
            try t.expectEqualStrings(expected_row.label, owned_entry.entry.label.?);
            try t.expectEqualStrings(expected_row.stamp, &owned_entry.entry.label_stamp.?);
        }
    }
    for (retained.labels, expected_rows) |label_bytes, expected_row| {
        try t.expectEqualStrings(expected_row.label, label_bytes);
    }
    try t.expectEqual(@as(usize, 0), request_attempts);
}

const projection_fixture =
    \\{"type":"session","id":"t","version":3,"cwd":"/foreign"}
    \\{"type":"message","id":"a","parentId":null,"message":{"role":"user","content":"forgotten"}}
    \\{"type":"message","id":"sibling","parentId":"a","message":{"role":"assistant","content":"not on this branch"}}
    \\{"type":"message","id":"b","parentId":"a","message":{"role":"user","content":"superseded"}}
    \\{"type":"message","id":"c","parentId":"b","message":{"role":"system","content":"do not import"}}
    \\{"type":"custom","id":"d","parentId":"c","data":"unseen"}
    \\{"type":"compaction","id":"e","parentId":"d","firstKeptEntryId":"a","summary":"ignored"}
    \\{"type":"message","id":"f","parentId":"e","message":{"role":"assistant","content":null}}
    \\{"type":"compaction","id":"g","parentId":"f","firstKeptEntryId":"b","summary":"final"}
    \\{"type":"context_edit","id":"h","parentId":"g","targetId":"b","replacement":{"content":"intermediate"}}
    \\{"type":"context_edit","id":"i","parentId":"h","targetId":"b","replacement":{"content":"edited"}}
    \\{"type":"custom_message","id":"j","parentId":"i","customType":"note","display":true}
    \\{"type":"context_edit","id":"k","parentId":"j","targetId":"j","replacement":null}
;

test "SDK detached Pi projection clears the latest blank title without changing selected rows or other views" {
    const t = std.testing;
    const a = t.allocator;
    const head =
        \\{"type":"session","version":3,"id":"pi-detached-title","cwd":"."}
        \\{"type":"session_info","id":"old-title","parentId":null,"name":"earlier title"}
        \\{"type":"message","id":"early","parentId":"old-title","message":{"role":"user","content":"early selected text"}}
        \\{"type":"message","id":"later","parentId":"old-title","message":{"role":"user","content":"other branch text"}}
    ;
    const blank = head ++ "\n{\"type\":\"session_info\",\"id\":\"latest-title\",\"parentId\":\"later\",\"name\":\" \\u00a0\\u3000 \"}";
    const nonblank = head ++ "\n{\"type\":\"session_info\",\"id\":\"latest-title\",\"parentId\":\"later\",\"name\":\"  intact title\\u00a0 \"}";
    const blank_value = " \u{a0}\u{3000} ";
    const TitleRead = struct {
        bytes: []const u8,
        offset: usize = 0,
        eof_checks: usize = 0,

        fn read(raw: ?*anyopaque, dest: []u8) ArchiveReader.Error!usize {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const count = @min(@min(dest.len, 7), self.bytes.len - self.offset);
            if (count == 0) {
                self.eof_checks += 1;
                return 0;
            }
            @memcpy(dest[0..count], self.bytes[self.offset..][0..count]);
            self.offset += count;
            return count;
        }
    };

    var direct = try inspectPiProjection(a, blank, "early");
    defer direct.deinit();
    var from_reader = captured: {
        const supplied = try a.dupe(u8, blank);
        defer a.free(supplied);
        var selected = [_]u8{ 'e', 'a', 'r', 'l', 'y' };
        var source: TitleRead = .{ .bytes = supplied };
        var outcome = try inspectPiProjectionFromReader(a, .{ .context = &source, .readFn = TitleRead.read }, supplied.len, &selected);
        errdefer outcome.deinit();
        try t.expectEqual(supplied.len, source.offset);
        try t.expectEqual(@as(usize, 1), source.eof_checks);
        @memset(supplied, 'x');
        @memset(&selected, 'x');
        break :captured outcome;
    };
    defer from_reader.deinit();
    for ([_]*const PiProjection{ &direct, &from_reader }) |projection| {
        try t.expectEqualStrings("", projection.history.name);
        try t.expectEqualStrings("early", projection.context.selected_leaf.?);
        try t.expectEqualStrings("early", projection.history.leaf.?);
        try t.expectEqual(@as(usize, 1), projection.history.entries.len);
        try t.expectEqualStrings("early selected text", projection.history.entries[0].content);
        try t.expectEqualStrings("old-title", projection.context.entries[0].id);
    }

    var active = try inspectPiProjection(a, blank, null);
    defer active.deinit();
    try t.expectEqualStrings("", active.history.name);
    try t.expectEqualStrings("latest-title", active.context.selected_leaf.?);
    try t.expectEqualStrings("later", active.history.leaf.?);
    try t.expectEqualStrings("other branch text", active.history.entries[0].content);

    var still_literal = try inspectPiProjection(a, nonblank, "early");
    defer still_literal.deinit();
    try t.expectEqualStrings("  intact title\u{a0} ", still_literal.history.name);
    try t.expectEqualStrings("early", still_literal.history.leaf.?);

    var common_pi = try inspectJsonl(a, blank, .{ .leaf = "early" });
    defer common_pi.deinit();
    try t.expectEqualStrings(blank_value, common_pi.name);
    try t.expectEqualStrings("early", common_pi.leaf.?);

    const native =
        \\{"type":"header","id":"native-detached-title","cwd":".","name":" \u00a0\u3000 "}
        \\{"type":"message","id":"native","parentId":null,"role":"user","content":"native text"}
    ;
    var common_native = try inspectJsonl(a, native, .active);
    defer common_native.deinit();
    try t.expectEqualStrings(blank_value, common_native.name);
    try t.expectEqualStrings("native text", common_native.entries[0].content);
    try t.expectError(error.InvalidSession, inspectPiProjection(a, native, null));
}

test "Pi projection owns source IDs, last edit IDs and visible message positions" {
    const t = std.testing;
    const source = try t.allocator.dupe(u8, projection_fixture);
    defer t.allocator.free(source);
    var result = try inspectPiProjection(t.allocator, source, null);
    defer result.deinit();
    @memset(source, 'x');
    try t.expectEqualStrings("k", result.context.selected_leaf.?);
    try t.expectEqualStrings("f", result.history.leaf.?);
    try t.expectEqual(@as(usize, 3), result.history.entries.len);
    try t.expectEqualStrings("[Compaction summary]\nfinal", result.history.entries[0].content);
    try t.expectEqualStrings("edited", result.history.entries[1].content);
    try t.expectEqualStrings("", result.history.entries[2].content);
    const ctx = result.context.entries;
    try t.expectEqual(@as(usize, 9), ctx.len);
    const source_positions = [_]usize{ 7, 2, 4, 5, 6, 8, 9, 10, 11 };
    const messages = [_]?usize{ 0, 1, null, null, 2, null, null, null, null };
    for (ctx, "gbdefhijk", source_positions, messages) |entry, id, pos, message| {
        try t.expectEqualStrings(&.{id}, entry.id);
        try t.expectEqual(pos, entry.source_index);
        try t.expectEqual(message, entry.message_index);
        if (message) |i| try t.expectEqualStrings(entry.id, result.history.entries[i].id);
    }
    try t.expectEqualStrings("i", ctx[1].edit_id.?);
    try t.expectEqualStrings("k", ctx[7].edit_id.?);
    try t.expectEqualStrings("custom", ctx[2].kind);

    var sibling = try inspectPiProjection(t.allocator, projection_fixture, "sibling");
    defer sibling.deinit();
    try t.expectEqual(@as(usize, 2), sibling.context.entries.len);
    try t.expectEqualStrings("not on this branch", sibling.history.entries[1].content);
    var early = try inspectPiProjection(t.allocator, projection_fixture, "j");
    defer early.deinit();
    try t.expectEqualStrings("", early.history.entries[3].content);
    try t.expect(early.context.entries[7].edit_id == null);
    try t.expectError(error.UnknownEntry, inspectPiProjection(t.allocator, projection_fixture, "no"));
}

test "SDK selected Pi import owns the edited branch after caller bytes are overwritten" {
    const t = std.testing;
    const a = t.allocator;
    const ImportRequestProbe = struct {
        fn unexpected(raw: *anyopaque) anyerror!ai.ModelResponse {
            const attempted: *usize = @ptrCast(@alignCast(raw));
            attempted.* += 1;
            return error.UnexpectedArchiveImportRequest;
        }

        fn rejectCompletion(raw: *anyopaque, _: Allocator, _: []const ai.ChatMessage, _: []const u8) anyerror!ai.ModelResponse {
            return unexpected(raw);
        }

        fn rejectStreaming(raw: *anyopaque, _: Allocator, _: []const ai.ChatMessage, _: []const u8, _: @import("ai/sse.zig").Sink) anyerror!ai.ModelResponse {
            return unexpected(raw);
        }
    };
    // An empty, in-process mock counts attempted requests even if the caller
    // would have swallowed its error. It has no model responses or transport.
    var import_requests: usize = 0;
    var live = try createAgentSession(a, t.io, .{
        .client = .{ .ptr = &import_requests, .completeFn = ImportRequestProbe.rejectCompletion, .streamFn = ImportRequestProbe.rejectStreaming },
        .id = "owned-pi-import",
    });
    defer live.deinit();
    const caller_archive = try a.dupe(u8, projection_fixture);
    defer a.free(caller_archive);

    // The final raw edit removes j. This copy must use the earlier exact leaf.
    try live.importJsonl(caller_archive, .{ .leaf = "j" });
    @memset(caller_archive, 'x');

    var imported_history = try live.getEntries(a);
    defer imported_history.deinit();
    try t.expectEqualStrings("j", imported_history.leaf.?);
    const expected_rows = [_]struct {
        id: []const u8,
        parent: ?[]const u8,
        content: []const u8,
    }{
        .{ .id = "g", .parent = null, .content = "[Compaction summary]\nfinal" },
        .{ .id = "b", .parent = "g", .content = "edited" },
        .{ .id = "f", .parent = "b", .content = "" },
        .{ .id = "j", .parent = "f", .content = "" },
    };
    // getEntries includes inactive branches, not just the active ancestry.
    try t.expectEqual(expected_rows.len, imported_history.entries.len);
    for (imported_history.entries, expected_rows) |owned_entry, expected_row| {
        try t.expectEqualStrings(expected_row.id, owned_entry.id);
        try t.expectEqual(expected_row.parent == null, owned_entry.parent_id == null);
        if (expected_row.parent) |parent_id| try t.expectEqualStrings(parent_id, owned_entry.parent_id.?);
        try t.expectEqualStrings(expected_row.content, owned_entry.content);
    }
    for ([_][]const u8{ "a", "sibling", "c", "d", "e", "h", "i", "k" }) |omitted_id| {
        try t.expect(live.store.session.entry(omitted_id) == null);
    }
    try t.expect(!std.mem.eql(u8, "t", imported_history.session_id));
    try t.expect(!std.mem.eql(u8, "owned-pi-import", imported_history.session_id));
    try t.expectEqualStrings(".", live.store.session.cwd);
    try t.expect(live.store.session.parent_session == null and !live.store.session.foreign_source);
    try t.expect(live.store.path == null);
    try t.expectEqual(@as(usize, 0), import_requests);
}

test "SDK caller reader owns isolated earlier and sibling Pi projections" {
    const t = std.testing;
    const a = t.allocator;
    // h and side-edit are separate children of g; the old fixture already
    // extends h with later edits. Each exact branch edits b independently.
    const new_sibling =
        \\{"type":"context_edit","id":"side-edit","parentId":"g","targetId":"b","replacement":{"content":"sibling edition"}}
    ;
    const archive = projection_fixture ++ "\n" ++ new_sibling;
    const Source = struct {
        bytes: []const u8 = archive,
        offset: usize = 0,
        calls: usize = 0,
        eof_checks: usize = 0,
        last_request: usize = 0,
        replace_leaf: ?[]u8 = null,
        cancel_after: ?usize = null,
        fail_eof: bool = false,

        fn reader(self: *@This()) ArchiveReader {
            return .{ .context = self, .readFn = read };
        }

        fn read(raw: ?*anyopaque, dest: []u8) ArchiveReader.Error!usize {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (dest.len == 0) return error.ReadFailed;
            self.calls += 1;
            self.last_request = dest.len;
            if (self.calls == 1) {
                if (self.replace_leaf) |leaf| @memset(leaf, 'x');
            }
            if (self.cancel_after) |stop| {
                if (self.offset >= stop) return error.Canceled;
            }
            if (self.offset == self.bytes.len) {
                self.eof_checks += 1;
                if (self.fail_eof) return error.ReadFailed;
                return 0;
            }
            const count = @min(@min(dest.len, 11), self.bytes.len - self.offset);
            @memcpy(dest[0..count], self.bytes[self.offset..][0..count]);
            self.offset += count;
            return count;
        }

        fn allocationPass(allocator: Allocator) !void {
            var source: @This() = .{};
            var projection = try inspectPiProjectionFromReader(allocator, source.reader(), archive.len, "h");
            defer projection.deinit();
        }
    };
    var held = capture: {
        const caller_bytes = try a.dupe(u8, archive);
        defer a.free(caller_bytes);
        var requested = [_]u8{'h'};
        var selected_source: Source = .{ .bytes = caller_bytes, .replace_leaf = &requested };
        var earlier = try inspectPiProjectionFromReader(a, selected_source.reader(), caller_bytes.len, &requested);
        errdefer earlier.deinit();
        try t.expectEqualStrings("x", &requested);
        try t.expect(selected_source.calls > 2);
        try t.expectEqual(caller_bytes.len, selected_source.offset);
        try t.expectEqual(@as(usize, 1), selected_source.eof_checks);
        try t.expectEqual(@as(usize, 1), selected_source.last_request);

        var sibling_source: Source = .{ .bytes = caller_bytes };
        const sibling = try inspectPiProjectionFromReader(a, sibling_source.reader(), caller_bytes.len, null);
        @memset(caller_bytes, 'x');
        break :capture .{ .earlier = earlier, .sibling = sibling };
    };
    defer held.earlier.deinit();
    defer held.sibling.deinit();

    var earlier_bytes = try inspectPiProjection(a, archive, "h");
    defer earlier_bytes.deinit();
    var sibling_bytes = try inspectPiProjection(a, archive, "side-edit");
    defer sibling_bytes.deinit();
    try t.expectEqualDeep(earlier_bytes.context.entries, held.earlier.context.entries);
    try t.expectEqualDeep(sibling_bytes.context.entries, held.sibling.context.entries);
    try t.expectEqualDeep(earlier_bytes.history.entries, held.earlier.history.entries);
    try t.expectEqualDeep(sibling_bytes.history.entries, held.sibling.history.entries);
    try t.expectEqualStrings("h", held.earlier.context.selected_leaf.?);
    try t.expectEqualStrings("side-edit", held.sibling.context.selected_leaf.?);
    for ([_]*const PiProjection{ &held.earlier, &held.sibling }) |projection| {
        try t.expectEqualStrings("f", projection.history.leaf.?);
        const expected = [_][]const u8{ "g", "b", "f" };
        try t.expectEqual(expected.len, projection.history.entries.len);
        for (projection.history.entries, expected) |row, id| try t.expectEqualStrings(id, row.id);
        const edited = projection.context.entries[1];
        try t.expectEqualStrings("b", edited.id);
        try t.expectEqual(@as(usize, 2), edited.source_index);
        try t.expectEqual(@as(?usize, 1), edited.message_index);
        try t.expectEqualStrings(projection.context.selected_leaf.?, edited.edit_id.?);
        const raw_tip = projection.context.entries[projection.context.entries.len - 1];
        try t.expectEqualStrings(projection.context.selected_leaf.?, raw_tip.id);
        try t.expectEqualStrings("context_edit", raw_tip.kind);
        try t.expect(raw_tip.message_index == null);
    }
    try t.expectEqualStrings("intermediate", held.earlier.history.entries[1].content);
    try t.expectEqualStrings("sibling edition", held.sibling.history.entries[1].content);
    try t.expectEqual(@as(usize, 8), held.earlier.context.entries[held.earlier.context.entries.len - 1].source_index);
    try t.expectEqual(@as(usize, 12), held.sibling.context.entries[held.sibling.context.entries.len - 1].source_index);
    for (held.earlier.context.entries) |row| {
        for ([_][]const u8{ "side-edit", "sibling", "i", "j", "k" }) |outside| {
            try t.expect(!std.mem.eql(u8, row.id, outside));
        }
    }
    for (held.sibling.context.entries) |row| {
        for ([_][]const u8{ "h", "i", "j", "k" }) |outside| try t.expect(!std.mem.eql(u8, row.id, outside));
    }

    var missing: Source = .{};
    try t.expectError(error.UnknownEntry, inspectPiProjectionFromReader(a, missing.reader(), archive.len, "not-stored"));
    var short: Source = .{};
    try t.expectError(error.ArchiveLengthMismatch, inspectPiProjectionFromReader(a, short.reader(), archive.len + 1, "h"));
    try t.expectEqual(@as(usize, 1), short.eof_checks);
    var interrupted: Source = .{ .cancel_after = 11 };
    var cancel_memory = t.FailingAllocator.init(a, .{});
    try t.expectError(error.Canceled, inspectPiProjectionFromReader(cancel_memory.allocator(), interrupted.reader(), archive.len, "h"));
    try t.expectEqual(@as(usize, 11), interrupted.offset);
    try t.expectEqual(@as(usize, 2), interrupted.calls);
    try t.expectEqual(@as(usize, 0), interrupted.eof_checks);
    try t.expectEqual(archive.len + 1, cancel_memory.allocated_bytes);
    try t.expectEqual(cancel_memory.allocated_bytes, cancel_memory.freed_bytes);
    var failed_probe: Source = .{ .fail_eof = true };
    try t.expectError(error.ReadFailed, inspectPiProjectionFromReader(a, failed_probe.reader(), archive.len, "h"));
    try t.expectEqual(@as(usize, 1), failed_probe.eof_checks);
    try t.expectEqual(@as(usize, 1), failed_probe.last_request);
    var over_limit: Source = .{};
    var no_allocation = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    try t.expectError(error.SessionTooLarge, inspectPiProjectionFromReader(no_allocation.allocator(), over_limit.reader(), agent.Session.max_session_bytes + 1, null));
    try t.expect(over_limit.calls == 0 and !no_allocation.has_induced_failure);

    // Both staging copies succeeded, and this real failure is after EOF
    // in the old detached Pi parser. No context or history escapes.
    var after_eof: Source = .{};
    var forced = t.FailingAllocator.init(a, .{ .fail_index = 2, .resize_fail_index = 0 });
    try t.expectError(error.OutOfMemory, inspectPiProjectionFromReader(forced.allocator(), after_eof.reader(), archive.len, "h"));
    try t.expect(forced.has_induced_failure);
    try t.expectEqual(archive.len, after_eof.offset);
    try t.expectEqual(@as(usize, 1), after_eof.eof_checks);
    try t.expectEqual(archive.len + 1, forced.allocated_bytes);
    try t.expectEqual(forced.allocated_bytes, forced.freed_bytes);
    try t.checkAllAllocationFailures(a, Source.allocationPass, .{});
}

test "SDK detached Pi readers keep selected provenance separate from transcript presentation" {
    const t = std.testing;
    const a = t.allocator;
    const sibling_edit =
        \\{"type":"context_edit","id":"transcript-side","parentId":"g","targetId":"b","replacement":{"content":"separate sibling text"}}
    ;
    const archive = projection_fixture ++ "\n" ++ sibling_edit;
    const Feed = struct {
        remaining: []const u8,

        fn reader(self: *@This()) ArchiveReader {
            return .{ .context = self, .readFn = read };
        }

        fn read(raw: ?*anyopaque, dest: []u8) ArchiveReader.Error!usize {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const count = @min(dest.len, self.remaining.len);
            @memcpy(dest[0..count], self.remaining[0..count]);
            self.remaining = self.remaining[count..];
            return count;
        }
    };

    var owned = capture: {
        const caller_bytes = try a.dupe(u8, archive);
        defer a.free(caller_bytes);
        var selected_leaf = [_]u8{'h'};
        var projection_feed: Feed = .{ .remaining = caller_bytes };
        var projection = try inspectPiProjectionFromReader(a, projection_feed.reader(), caller_bytes.len, &selected_leaf);
        defer projection.deinit();
        var selected_feed: Feed = .{ .remaining = caller_bytes };
        var selected = try inspectJsonlTranscriptFromReader(a, selected_feed.reader(), caller_bytes.len, &selected_leaf);
        errdefer selected.deinit();
        var sibling_feed: Feed = .{ .remaining = caller_bytes };
        var sibling = try inspectJsonlTranscriptFromReader(a, sibling_feed.reader(), caller_bytes.len, null);
        errdefer sibling.deinit();

        try t.expectEqualStrings("h", projection.context.selected_leaf.?);
        try t.expectEqualStrings("f", projection.history.leaf.?);
        try t.expectEqualStrings("b", projection.context.entries[1].id);
        try t.expectEqualStrings("h", projection.context.entries[1].edit_id.?);
        try t.expectEqual(@as(?usize, 1), projection.context.entries[1].message_index);
        try t.expectEqual(@as(usize, 3), projection.history.entries.len);
        try t.expectEqualStrings("[Compaction summary]\nfinal", projection.history.entries[0].content);
        try t.expectEqual(projection.history.entries.len, selected.rows.len);
        for (projection.history.entries, selected.rows) |entry, row| {
            try t.expectEqualStrings(entry.id, row.entryId);
        }
        try t.expectEqualStrings(projection.history.entries[1].content, selected.rows[1].text.?);

        @memset(caller_bytes, 'x');
        @memset(&selected_leaf, 'x');
        break :capture .{ .selected = selected, .sibling = sibling };
    };
    defer owned.selected.deinit();
    defer owned.sibling.deinit();

    const retained_ids = [_][]const u8{ "g", "b", "f" };
    for ([_]*const Transcript{ &owned.selected, &owned.sibling }) |snapshot| {
        try t.expectEqual(retained_ids.len, snapshot.rows.len);
        for (snapshot.rows, retained_ids) |row, id| try t.expectEqualStrings(id, row.entryId);
        try t.expect(snapshot.rows[0].kind == .summary and snapshot.rows[0].omitted == .summary and snapshot.rows[0].text == null);
    }
    try t.expectEqualStrings("intermediate", owned.selected.rows[1].text.?);
    try t.expectEqualStrings("separate sibling text", owned.sibling.rows[1].text.?);
}

test "Pi projection reads model changes along the whole branch, even before the kept range" {
    const t = std.testing;
    const data =
        \\{"type":"session","id":"t","version":3,"cwd":"/irrelevant"}
        \\{"type":"thinking_level_change","id":"q","parentId":null,"thinkingLevel":"minimal"}
        \\{"type":"model_change","id":"m","parentId":"q","provider":"mock","modelId":"earlier"}
        \\{"type":"message","id":"s","parentId":"m","message":{"role":"assistant","model":"sibling","provider":"external"}}
        \\{"type":"message","id":"t","parentId":"m","message":{"role":"user","content":"kept"}}
        \\{"type":"compaction","id":"u","parentId":"t","firstKeptEntryId":"t","summary":"new"}
    ;
    var current = try inspectPiProjection(t.allocator, data, null);
    defer current.deinit();
    try t.expectEqualStrings("minimal", current.context.thinking_level);
    try t.expectEqualStrings("earlier", current.context.model.?.model_id);
    try t.expectEqualStrings("mock", current.context.model.?.provider);
    try t.expectEqual(@as(usize, 2), current.context.entries.len);
    var previous = try inspectPiProjection(t.allocator, data, "s");
    defer previous.deinit();
    try t.expectEqualStrings("sibling", previous.context.model.?.model_id);
    try t.expectEqualStrings("external", previous.context.model.?.provider);
}

fn allocationProjection(a: Allocator) !void {
    var result = try inspectPiProjection(a, projection_fixture, null);
    defer result.deinit();
}

test "SDK detached Pi readers preserve capped text without exposing tool arguments" {
    const t = std.testing;
    const a = t.allocator;
    const start =
        \\{"type":"session","version":3,"id":"capped-detached-projection","cwd":"inert"}
        \\{"type":"message","id":"base","parentId":null,"message":{"role":"user","content":"original fictional question","timestamp":1}}
    ;
    const archive = start ++ "\n" ++
        \\{"type":"message","id":"capped","parentId":"base","message":{"role":"assistant","provider":"fixture","api":"fixture","model":"fictional","timestamp":2,"usage":{"input":1,"output":2,"cacheRead":0,"cacheWrite":0,"totalTokens":3,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0}},"stopReason":"length","content":[{"type":"text","text":"Visible capped reply"},{"type":"thinking","thinking":"hidden reasoning fixture"},{"type":"toolCall","id":"capped-call","name":"fixture-not-executed","arguments":{"fixture":"do not project arguments"}}]}}
        \\{"type":"message","id":"capped-result","parentId":"capped","message":{"role":"toolResult","toolCallId":"capped-call","toolName":"fixture-not-executed","isError":true,"content":[{"type":"text","text":"Fictional tool was not run"}],"timestamp":3}}
        \\{"type":"message","id":"ordinary","parentId":"base","message":{"role":"assistant","stopReason":"toolUse","content":[{"type":"text","text":"Separate sibling"},{"type":"toolCall","id":"ordinary-call","name":"fixture-ordinary","arguments":{"fixture":"retained ordinary arguments"}}]}}
        \\{"type":"message","id":"ordinary-result","parentId":"ordinary","message":{"role":"toolResult","toolCallId":"ordinary-call","toolName":"fixture-ordinary","isError":false,"content":[{"type":"text","text":"Fictional ordinary result"}],"timestamp":4}}
    ;
    const malformed = start ++ "\n" ++
        \\{"type":"message","id":"malformed","parentId":"base","message":{"role":"assistant","stopReason":"length","content":[{"type":"toolCall","id":"bad","name":"fixture-invalid","arguments":[]}]}}
    ;
    const CappedPiHistoryFeed = struct {
        remaining: []const u8,
        eof_probes: usize = 0,

        fn borrowed(self: *@This()) ArchiveReader {
            return .{ .context = self, .readFn = provide };
        }

        fn provide(raw: ?*anyopaque, dest: []u8) ArchiveReader.Error!usize {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.remaining.len == 0) {
                self.eof_probes += 1;
                return 0;
            }
            const count = @min(@min(dest.len, 7), self.remaining.len);
            @memcpy(dest[0..count], self.remaining[0..count]);
            self.remaining = self.remaining[count..];
            return count;
        }
    };

    var owned = capture: {
        const bytes = try a.dupe(u8, archive);
        defer a.free(bytes);
        var leaf = "capped-result".*;
        var direct = try inspectPiProjection(a, bytes, &leaf);
        errdefer direct.deinit();
        var feed: CappedPiHistoryFeed = .{ .remaining = bytes };
        var streamed = try inspectPiProjectionFromReader(a, feed.borrowed(), bytes.len, &leaf);
        errdefer streamed.deinit();
        try t.expectEqual(@as(usize, 1), feed.eof_probes);
        @memset(bytes, 'x');
        @memset(&leaf, 'x');
        break :capture .{ .direct = direct, .streamed = streamed };
    };
    defer owned.direct.deinit();
    defer owned.streamed.deinit();

    const retained = [_][]const u8{ "base", "capped", "capped-result" };
    for ([_]*const PiProjection{ &owned.direct, &owned.streamed }) |result| {
        try t.expectEqualStrings("capped-result", result.context.selected_leaf.?);
        try t.expectEqualStrings("capped-result", result.history.leaf.?);
        try t.expectEqual(retained.len, result.context.entries.len);
        try t.expectEqual(retained.len, result.history.entries.len);
        for (retained, result.context.entries, result.history.entries, 0..) |id, entry, row, i| {
            try t.expectEqualStrings(id, entry.id);
            try t.expectEqualStrings(id, row.id);
            try t.expectEqual(i, entry.source_index);
            try t.expectEqual(@as(?usize, i), entry.message_index);
        }
        const assistant = result.history.entries[1];
        try t.expectEqualStrings("base", assistant.parent_id.?);
        try t.expectEqualStrings("Visible capped reply", assistant.content);
        try t.expectEqual(@as(?agent.session.StopReason, .length), assistant.stop_reason);
        try t.expect(assistant.tool_calls_json == null and !assistant.is_error);
        const diagnostic = result.history.entries[2];
        try t.expectEqualStrings("capped", diagnostic.parent_id.?);
        try t.expectEqualStrings("tool", diagnostic.role);
        try t.expectEqualStrings("capped-call", diagnostic.tool_call_id.?);
        try t.expectEqualStrings("Fictional tool was not run", diagnostic.content);
        try t.expect(diagnostic.is_error);
    }

    var ordinary = try inspectPiProjection(a, archive, null);
    defer ordinary.deinit();
    try t.expectEqualStrings("ordinary-result", ordinary.context.selected_leaf.?);
    try t.expectEqual(@as(usize, 3), ordinary.history.entries.len);
    try t.expectEqualStrings("ordinary", ordinary.history.entries[1].id);
    try t.expectEqual(@as(?agent.session.StopReason, .toolUse), ordinary.history.entries[1].stop_reason);
    try t.expect(std.mem.indexOf(u8, ordinary.history.entries[1].tool_calls_json.?, "retained ordinary arguments") != null);
    try t.expect(!ordinary.history.entries[2].is_error);
    try t.expectError(error.InvalidSession, inspectPiProjection(a, malformed, null));

    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "capped-import-guard", .tools = &.{} });
    defer live.deinit();
    _ = try live.store.session.appendMessage(null, "user", "held original history", null, null);
    const before = try live.checkpointActiveHistory();
    const view: ArchiveView = .{ .leaf = "capped-result" };
    try t.expectError(error.InvalidStopReason, live.importJsonl(archive, view));
    var live_feed: CappedPiHistoryFeed = .{ .remaining = archive };
    try t.expectError(error.InvalidStopReason, live.importJsonlFromReader(live_feed.borrowed(), archive.len, view));
    try t.expectEqual(@as(usize, 1), live_feed.eof_probes);
    try t.expectEqualDeep(before, try live.checkpointActiveHistory());
    var state_after = try live.getMessages(a);
    defer state_after.deinit();
    try t.expectEqual(@as(usize, 1), state_after.entries.len);
    try t.expectEqualStrings("held original history", state_after.entries[0].content);
    try t.expect(!live.running and !live.reading_archive and live.pending() == 0 and live.store.path == null);
    try t.expectEqual(@as(usize, 0), mock.index);
}

test "SDK detached transcript readers retain capped Pi text without provisional calls" {
    const t = std.testing;
    const a = t.allocator;
    const capped =
        \\{"type":"session","version":3,"id":"capped-transcript","cwd":"fictional"}
        \\{"type":"message","id":"root","parentId":null,"message":{"role":"user","content":"fictional question"}}
        \\{"type":"custom_message","id":"note","parentId":"root","customType":"fixture","display":false,"content":"hidden custom payload"}
        \\{"type":"message","id":"capped","parentId":"note","message":{"role":"assistant","stopReason":"length","content":[{"type":"text","text":"Visible capped text"},{"type":"thinking","thinking":"hidden reasoning payload"},{"type":"toolCall","id":"queued-not-executed","name":"fictional","arguments":{"note":"provisional argument payload"}}]}}
        \\{"type":"message","id":"capped-result","parentId":"capped","message":{"role":"toolResult","toolCallId":"queued-not-executed","toolName":"fictional","isError":true,"content":[{"type":"text","text":"hidden capped diagnostic payload"}]}}
    ;
    const ordinary =
        \\{"type":"message","id":"ordinary","parentId":"root","message":{"role":"assistant","stopReason":"toolUse","content":[{"type":"text","text":"Ordinary sibling text"},{"type":"toolCall","id":"completed-call","name":"fictional","arguments":{"note":"ordinary argument payload"}}]}}
        \\{"type":"message","id":"ordinary-result","parentId":"ordinary","message":{"role":"toolResult","toolCallId":"completed-call","toolName":"fictional","isError":false,"content":[{"type":"text","text":"hidden ordinary result payload"}]}}
    ;
    const archive = capped ++ "\n" ++ ordinary;
    const CappedTranscriptFixtureFeed = struct {
        remaining: []const u8,
        eof_checks: usize = 0,

        fn reader(self: *@This()) ArchiveReader {
            return .{ .context = self, .readFn = read };
        }

        fn read(raw: ?*anyopaque, dest: []u8) ArchiveReader.Error!usize {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.remaining.len == 0) {
                self.eof_checks += 1;
                return 0;
            }
            const count = @min(@min(dest.len, 11), self.remaining.len);
            @memcpy(dest[0..count], self.remaining[0..count]);
            self.remaining = self.remaining[count..];
            return count;
        }
    };

    var owned = capture: {
        const caller_bytes = try a.dupe(u8, archive);
        defer a.free(caller_bytes);
        var selected = "capped-result".*;
        var from_bytes = try inspectJsonlTranscript(a, caller_bytes, &selected);
        errdefer from_bytes.deinit();
        var feed: CappedTranscriptFixtureFeed = .{ .remaining = caller_bytes };
        var from_reader = try inspectJsonlTranscriptFromReader(a, feed.reader(), caller_bytes.len, &selected);
        errdefer from_reader.deinit();
        try t.expectEqual(@as(usize, 1), feed.eof_checks);
        @memset(caller_bytes, 'x');
        @memset(&selected, 'x');
        break :capture .{ .from_bytes = from_bytes, .from_reader = from_reader };
    };
    defer owned.from_bytes.deinit();
    defer owned.from_reader.deinit();
    var capped_active = try inspectJsonlTranscript(a, capped, null);
    defer capped_active.deinit();
    for ([_]*const Transcript{ &owned.from_bytes, &owned.from_reader, &capped_active }) |view| {
        const ids = [_][]const u8{ "root", "note", "capped", "capped-result" };
        try t.expectEqual(ids.len, view.rows.len);
        for (view.rows, ids) |row, id| try t.expectEqualStrings(id, row.entryId);
        try t.expectEqualStrings("fictional question", view.rows[0].text.?);
        try t.expect(view.rows[1].text == null and view.rows[1].omitted == .custom);
        try t.expectEqualStrings("Visible capped text", view.rows[2].text.?);
        try t.expectEqual(@as(?agent.session.StopReason, .length), view.rows[2].stopReason);
        try t.expect(!view.rows[2].hasToolCalls and view.rows[2].omitted == null);
        try t.expect(view.rows[3].text == null and view.rows[3].omitted == .tool);
    }

    var completed_sibling = try inspectJsonlTranscript(a, archive, null);
    defer completed_sibling.deinit();
    try t.expectEqual(@as(usize, 3), completed_sibling.rows.len);
    try t.expectEqualStrings("ordinary", completed_sibling.rows[1].entryId);
    try t.expectEqualStrings("Ordinary sibling text", completed_sibling.rows[1].text.?);
    try t.expectEqual(@as(?agent.session.StopReason, .toolUse), completed_sibling.rows[1].stopReason);
    try t.expect(completed_sibling.rows[1].hasToolCalls);
    try t.expectEqualStrings("ordinary-result", completed_sibling.rows[2].entryId);
    try t.expect(completed_sibling.rows[2].text == null and completed_sibling.rows[2].omitted == .tool);

    const malformed = capped ++ "\n" ++
        \\{"type":"message","id":"wrong","parentId":"root","message":{"role":"assistant","stopReason":"length","content":[{"type":"toolCall","id":"malformed-call","name":"fictional","arguments":[]}]}}
    ;
    try t.expectError(error.InvalidSession, inspectJsonlTranscript(a, malformed, "wrong"));
    var bad_feed: CappedTranscriptFixtureFeed = .{ .remaining = malformed };
    try t.expectError(error.InvalidSession, inspectJsonlTranscriptFromReader(a, bad_feed.reader(), malformed.len, "wrong"));
    try t.expectEqual(@as(usize, 1), bad_feed.eof_checks);

    const native =
        \\{"type":"header","id":"native-transcript-control","cwd":"fictional","tipId":"copy"}
        \\{"type":"message","id":"native-root","parentId":null,"role":"user","content":"native question"}
        \\{"type":"message","id":"copy","parentId":"native-root","role":"assistant","piZigEntryKind":"replay","content":"retained native text"}
        \\{"type":"message","id":"inactive","parentId":"native-root","role":"assistant","content":"inactive native sibling"}
    ;
    var native_active = try inspectJsonlTranscript(a, native, null);
    defer native_active.deinit();
    var native_explicit = try inspectJsonlTranscript(a, native, "copy");
    defer native_explicit.deinit();
    try t.expectEqualDeep(native_active.rows, native_explicit.rows);
    try t.expectEqual(@as(usize, 2), native_active.rows.len);
    try t.expectEqualStrings("copy", native_active.rows[1].entryId);
    try t.expectEqualStrings("retained native text", native_active.rows[1].text.?);
    try t.expectEqual(.message, native_active.rows[1].kind);

    const selected_history: ArchiveView = .{ .leaf = "capped-result" };
    try t.expectError(error.InvalidStopReason, inspectJsonl(a, archive, selected_history));
    try t.expectError(error.InvalidStopReason, inspectJsonl(a, archive, .tree));
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "capped-transcript-writable-guard" });
    defer live.deinit();
    const before = try live.checkpointActiveHistory();
    try t.expectError(error.InvalidStopReason, live.importJsonl(archive, selected_history));
    try t.expectEqualDeep(before, try live.checkpointActiveHistory());
    try t.expectEqual(@as(usize, 0), try live.getEntryCount());
    try t.expectEqual(@as(usize, 0), mock.index);
}

test "Pi projection cleans up fully after interrupted allocation" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationProjection, .{});
}

test "SDK caller archive reader bounds bytes and preserves the owner on refusal" {
    const t = std.testing;
    const a = t.allocator;
    const Watch = struct {
        imports: usize = 0,
        other_changes: usize = 0,
        queue_notices: usize = 0,
        requests: usize = 0,

        fn lifecycle(_: ?*anyopaque, _: NativeLifecycleEvent) void {}
        fn promptEvent(_: ?*anyopaque, _: Event) void {}

        fn sessionChange(raw: ?*anyopaque, change: NativeSessionChange) void {
            const watch: *@This() = @ptrCast(@alignCast(raw.?));
            if (change == .imported) watch.imports += 1 else watch.other_changes += 1;
        }

        fn queueChange(raw: ?*anyopaque, _: PendingQueueText) void {
            const watch: *@This() = @ptrCast(@alignCast(raw.?));
            watch.queue_notices += 1;
        }

        fn noCompletion(raw: *anyopaque, _: Allocator, _: []const ai.ChatMessage, _: []const u8) anyerror!ai.ModelResponse {
            const watch: *@This() = @ptrCast(@alignCast(raw));
            watch.requests += 1;
            return error.UnexpectedArchiveReaderModelCall;
        }

        fn noStream(raw: *anyopaque, allocator: Allocator, messages: []const ai.ChatMessage, schemas: []const u8, _: @import("ai/sse.zig").Sink) anyerror!ai.ModelResponse {
            return noCompletion(raw, allocator, messages, schemas);
        }

        fn expectHeld(watch: *const @This(), live: *AgentSession, history: *const History, checkpoint: ActiveHistoryCheckpoint, pending: QueueInventory) !void {
            try t.expectEqualDeep(@This(){}, watch.*);
            try t.expect(!live.running and !live.reading_archive and !live.queue.busy());
            try t.expect(live.store.session.dirty and live.store.path == null);
            try t.expectEqualStrings(".", live.store.session.cwd);
            try t.expectEqualDeep(checkpoint, try live.checkpointActiveHistory());
            try t.expectEqualDeep(pending, live.inspectPendingQueue(null).?);
            try t.expectEqual(QueueMode.@"one-at-a-time", live.queueMode(.steer));
            try t.expectEqual(@as(usize, 1), live.observers.items.len);
            var remaining = try live.getEntries(a);
            defer remaining.deinit();
            try t.expectEqualStrings(history.session_id, remaining.session_id);
            try t.expectEqualStrings(history.leaf.?, remaining.leaf.?);
            try t.expectEqual(history.entries.len, remaining.entries.len);
            for (history.entries, remaining.entries) |prior, current| {
                try t.expectEqualStrings(prior.id, current.id);
                try t.expectEqualStrings(prior.content, current.content);
                try t.expectEqualDeep(prior.parent_id, current.parent_id);
            }
        }
    };
    const Reentry = struct {
        owner: *AgentSession,
        token: Subscription,
        checked: bool = false,

        fn unusedRead(_: ?*anyopaque, _: []u8) ArchiveReader.Error!usize {
            return error.ReadFailed;
        }

        fn verify(check: *@This()) !void {
            const live = check.owner;
            try t.expect(live.state().running and !live.queue.busy());
            try t.expectError(error.AgentBusy, live.importJsonl("", .active));
            try t.expectError(error.AgentBusy, live.importJsonlFromReader(.{ .readFn = unusedRead }, 0, .active));
            try t.expectError(error.AgentBusy, live.setSessionName("reentrant rename"));
            try t.expectError(error.TurnAlreadyFinished, live.followUp("cannot enqueue from a reader"));
            try t.expect(!live.unsubscribe(check.token));
            live.setQueueMode(.steer, .all);
            try t.expectEqual(QueueMode.@"one-at-a-time", live.queueMode(.steer));
            var snapshot = try live.takePendingQueue(a);
            defer snapshot.deinit();
            try t.expect(snapshot.steering.len == 0 and snapshot.follow_up.len == 0);
            try t.expect(!live.abort());
            check.checked = true;
        }
    };
    const Source = struct {
        prefix: []const u8,
        length: usize,
        chunk_size: usize = 8 * 1024,
        used: usize = 0,
        calls: usize = 0,
        last_offer: usize = 0,
        fail_at: ?usize = null,
        failure: ArchiveReader.Error = error.Canceled,
        misreport: bool = false,
        reentry: ?*Reentry = null,
        change_leaf: ?[]u8 = null,

        fn reader(source: *@This()) ArchiveReader {
            return .{ .context = source, .readFn = supply };
        }

        fn supply(raw: ?*anyopaque, out: []u8) ArchiveReader.Error!usize {
            const source: *@This() = @ptrCast(@alignCast(raw.?));
            if (out.len == 0) return error.ReadFailed;
            source.calls += 1;
            source.last_offer = out.len;
            if (source.calls == 1) {
                if (source.reentry) |check| check.verify() catch return error.ReadFailed;
                if (source.change_leaf) |id| @memset(id, 'x');
            }
            if (source.fail_at) |pos| {
                if (source.used >= pos) return source.failure;
            }
            if (source.misreport) return out.len + 1;
            const count = @min(@min(out.len, source.chunk_size), source.length - source.used);
            const dest = out[0..count];
            @memset(dest, '\n');
            if (source.used < source.prefix.len) {
                const take = @min(count, source.prefix.len - source.used);
                @memcpy(dest[0..take], source.prefix[source.used..][0..take]);
            }
            source.used += count;
            return count;
        }
    };
    const native_data =
        \\{"type":"header","id":"reader-native","cwd":"foreign-metadata","tipId":"m2"}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"new question"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"assistant","content":"native answer"}
        \\{"type":"message","id":"m3","parentId":"m1","role":"assistant","content":"native inactive"}
    ;
    const unedited_pi =
        \\{"type":"session","version":3,"id":"reader-pi","cwd":"foreign-metadata"}
        \\{"type":"message","id":"root","parentId":null,"message":{"role":"user","content":"Pi root"}}
        \\{"type":"message","id":"left","parentId":"root","message":{"role":"assistant","content":"Pi older answer"}}
        \\{"type":"message","id":"right","parentId":"root","message":{"role":"assistant","content":"Pi active answer"}}
    ;
    var watch: Watch = .{};
    var live = try createAgentSession(a, t.io, .{
        .client = .{ .ptr = &watch, .completeFn = Watch.noCompletion, .streamFn = Watch.noStream },
        .id = "reader-existing-owner",
        .native_extension = .{
            .id = "archive-reader.fixture",
            .manifest = "{\"id\":\"archive-reader.fixture\",\"version\":2,\"capabilities\":[\"lifecycle\",\"session-transitions\"]}",
            .context = &watch,
            .receive = Watch.lifecycle,
            .observe_session = Watch.sessionChange,
        },
    });
    defer live.deinit();
    const root_id = try live.store.session.appendMessage(null, "user", "held root", null, null);
    const held_leaf = try live.store.session.appendMessage(root_id, "assistant", "held selected", null, null);
    _ = try live.store.session.appendMessage(root_id, "assistant", "held sibling", null, null);
    try live.store.session.setTip(held_leaf);
    var old_history = try live.getEntries(a);
    defer old_history.deinit();
    const old_checkpoint = try live.checkpointActiveHistory();

    try live.queue.push(.followUp, "held fictional draft", false);
    const queued_before = live.inspectPendingQueue(null).?;
    var untouched: Source = .{ .prefix = native_data, .length = native_data.len };
    try t.expectError(error.PendingMessages, live.importJsonlFromReader(untouched.reader(), native_data.len, .active));
    try t.expectEqual(@as(usize, 0), untouched.calls);
    try t.expectEqualDeep(queued_before, live.inspectPendingQueue(null).?);
    try live.clearQueue();

    try live.subscribePendingQueue(.{ .context = &watch, .receive = Watch.queueChange });
    const token = try live.subscribe(.{ .receive = Watch.promptEvent });
    const inventory = live.inspectPendingQueue(null).?;
    const max_bytes = agent.Session.max_session_bytes;
    try t.expectEqual(@as(usize, 33_554_432), max_bytes);
    var cap_allocator = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    {
        live.gpa = cap_allocator.allocator();
        defer live.gpa = a;
        try t.expectError(error.SessionTooLarge, live.importJsonlFromReader(untouched.reader(), max_bytes + 1, .active));
    }
    try t.expect(!cap_allocator.has_induced_failure and untouched.calls == 0);
    try watch.expectHeld(&live, &old_history, old_checkpoint, inventory);

    var stage_allocator = t.FailingAllocator.init(a, .{ .fail_index = 1 });
    {
        live.gpa = stage_allocator.allocator();
        defer live.gpa = a;
        try t.expectError(error.OutOfMemory, live.importJsonlFromReader(untouched.reader(), native_data.len, .{ .leaf = "m2" }));
    }
    try t.expect(stage_allocator.has_induced_failure and untouched.calls == 0);
    try t.expectEqual(@as(usize, 2), stage_allocator.allocated_bytes);
    try t.expectEqual(stage_allocator.allocated_bytes, stage_allocator.freed_bytes);
    try watch.expectHeld(&live, &old_history, old_checkpoint, inventory);

    var interrupted: Reentry = .{ .owner = &live, .token = token };
    var canceled_source: Source = .{ .prefix = native_data, .length = native_data.len, .chunk_size = 8, .fail_at = 8, .reentry = &interrupted };
    var canceled_allocator = t.FailingAllocator.init(a, .{});
    {
        live.gpa = canceled_allocator.allocator();
        defer live.gpa = a;
        try t.expectError(error.Canceled, live.importJsonlFromReader(canceled_source.reader(), native_data.len, .{ .leaf = "m2" }));
    }
    try t.expect(interrupted.checked);
    try t.expectEqual(@as(usize, 8), canceled_source.used);
    try t.expectEqual(@as(usize, 2), canceled_source.calls);
    try t.expectEqual(native_data.len + 2, canceled_allocator.allocated_bytes);
    try t.expectEqual(canceled_allocator.allocated_bytes, canceled_allocator.freed_bytes);
    try watch.expectHeld(&live, &old_history, old_checkpoint, inventory);

    // A syntactically complete prefix still fails if the declared bytes did
    // not arrive. An exact-size read still needs a successful EOF probe.
    const Refusal = struct {
        supplied: usize,
        declared: usize,
        fault: ?ArchiveReader.Error = null,
        bad_count: bool = false,
        expected: anyerror,
    };
    for ([_]Refusal{
        .{ .supplied = native_data.len, .declared = native_data.len + 1, .expected = error.ArchiveLengthMismatch },
        .{ .supplied = native_data.len + 1, .declared = native_data.len, .expected = error.ArchiveLengthMismatch },
        .{ .supplied = native_data.len, .declared = native_data.len, .fault = error.ReadFailed, .expected = error.ReadFailed },
        .{ .supplied = native_data.len, .declared = native_data.len, .bad_count = true, .expected = error.InvalidArchiveReadCount },
        .{ .supplied = max_bytes + 1, .declared = max_bytes, .expected = error.SessionTooLarge },
    }) |row| {
        var source: Source = .{
            .prefix = native_data,
            .length = row.supplied,
            .fail_at = if (row.fault != null) row.declared else null,
            .failure = row.fault orelse error.Canceled,
            .misreport = row.bad_count,
        };
        try t.expectError(row.expected, live.importJsonlFromReader(source.reader(), row.declared, .active));
        if (row.fault != null or row.supplied > row.declared) try t.expectEqual(@as(usize, 1), source.last_offer);
        if (row.supplied > row.declared) try t.expectEqual(row.declared + 1, source.used);
        if (row.supplied < row.declared) try t.expectEqual(row.supplied, source.used);
        if (row.declared == max_bytes) try t.expectEqual(max_bytes / source.chunk_size + 1, source.calls);
        try watch.expectHeld(&live, &old_history, old_checkpoint, inventory);
    }

    var edited_tree: Source = .{ .prefix = projection_fixture, .length = projection_fixture.len };
    try t.expectError(error.TreeRequiresProjection, live.importJsonlFromReader(edited_tree.reader(), projection_fixture.len, .tree));
    try watch.expectHeld(&live, &old_history, old_checkpoint, inventory);

    var unknown: Source = .{ .prefix = native_data, .length = native_data.len };
    try t.expectError(error.UnknownEntry, live.importJsonlFromReader(unknown.reader(), native_data.len, .{ .leaf = "not-stored" }));
    try watch.expectHeld(&live, &old_history, old_checkpoint, inventory);

    var exact: Source = .{ .prefix = native_data, .length = max_bytes };
    try live.importJsonlFromReader(exact.reader(), max_bytes, .active);
    try t.expectEqual(max_bytes, exact.used);
    try t.expectEqual(max_bytes / exact.chunk_size + 1, exact.calls);
    try t.expectEqual(@as(usize, 1), exact.last_offer);
    try t.expectEqualStrings("native answer", live.store.session.entry("m2").?.content);
    try t.expect(live.store.session.entry("m3") == null);
    try t.expectError(error.StaleActiveHistoryCheckpoint, live.getActiveEntriesSinceCheckpoint(a, old_checkpoint));

    var whole: Source = .{ .prefix = unedited_pi, .length = unedited_pi.len, .chunk_size = 11 };
    try live.importJsonlFromReader(whole.reader(), unedited_pi.len, .tree);
    try t.expectEqualStrings("Pi older answer", live.store.session.entry("left").?.content);
    try t.expectEqualStrings("Pi active answer", live.store.session.entry("right").?.content);
    try t.expectEqual(@as(usize, 3), try live.getEntryCount());
    try t.expect(whole.calls > 2 and whole.last_offer == 1);

    const caller_bytes = try a.dupe(u8, projection_fixture);
    defer a.free(caller_bytes);
    var requested_leaf = [_]u8{'j'};
    var selected: Source = .{ .prefix = caller_bytes, .length = caller_bytes.len, .chunk_size = 13, .change_leaf = &requested_leaf };
    try live.importJsonlFromReader(selected.reader(), caller_bytes.len, .{ .leaf = &requested_leaf });
    @memset(caller_bytes, 'x');
    try t.expectEqualStrings("x", &requested_leaf);
    try t.expectEqualStrings("j", live.state().active_leaf.?);
    try t.expectEqualStrings("edited", live.store.session.entry("b").?.content);
    try t.expect(live.store.session.entry("sibling") == null and live.store.session.entry("k") == null);
    try t.expectEqualStrings(".", live.store.session.cwd);
    try t.expect(live.store.path == null and live.store.session.parent_session == null);
    try t.expectEqualDeep(Watch{ .imports = 3 }, watch);
    try t.expect(!live.running and !live.reading_archive and !live.queue.busy());
    try t.expect(live.unsubscribe(token));
    live.setQueueMode(.steer, .all);
    try t.expectEqual(QueueMode.all, live.queueMode(.steer));
    var empty = try live.takePendingQueue(a);
    defer empty.deinit();
    try t.expect(empty.steering.len == 0 and empty.follow_up.len == 0);
    try t.expectEqual(@as(usize, 1), watch.queue_notices);
}

test "SDK archive reader inspection owns selected history and unwinds failures" {
    const t = std.testing;
    const a = t.allocator;
    const Source = struct {
        bytes: []const u8,
        offset: usize = 0,
        calls: usize = 0,
        eof_checks: usize = 0,
        last_request: usize = 0,
        cancel_after: ?usize = null,
        fail_eof: bool = false,
        overwrite_leaf: ?[]u8 = null,

        fn borrowed(self: *@This()) ArchiveReader {
            return .{ .context = self, .readFn = provide };
        }

        fn provide(raw: ?*anyopaque, dest: []u8) ArchiveReader.Error!usize {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (dest.len == 0) return error.ReadFailed;
            self.calls += 1;
            self.last_request = dest.len;
            if (self.calls == 1) {
                if (self.overwrite_leaf) |id| @memset(id, 'x');
            }
            if (self.cancel_after) |stop| {
                if (self.offset >= stop) return error.Canceled;
            }
            if (self.offset == self.bytes.len) {
                self.eof_checks += 1;
                if (self.fail_eof) return error.ReadFailed;
                return 0;
            }
            const count = @min(@min(dest.len, 7), self.bytes.len - self.offset);
            @memcpy(dest[0..count], self.bytes[self.offset..][0..count]);
            self.offset += count;
            return count;
        }

        fn inspectUnderAllocationFaults(allocator: Allocator) !void {
            var source: @This() = .{ .bytes = projection_fixture };
            var result = try inspectJsonlFromReader(allocator, source.borrowed(), projection_fixture.len, .{ .leaf = "h" });
            defer result.deinit();
        }
    };

    var held = capture: {
        const caller_bytes = try a.dupe(u8, projection_fixture);
        defer a.free(caller_bytes);
        var leaf = [_]u8{'h'};
        var source: Source = .{ .bytes = caller_bytes, .overwrite_leaf = &leaf };
        var owned = try inspectJsonlFromReader(a, source.borrowed(), caller_bytes.len, .{ .leaf = &leaf });
        errdefer owned.deinit();
        try t.expect(source.calls > 2);
        try t.expectEqual(caller_bytes.len, source.offset);
        try t.expectEqual(@as(usize, 1), source.eof_checks);
        try t.expectEqual(@as(usize, 1), source.last_request);
        try t.expectEqualStrings("x", &leaf);
        @memset(caller_bytes, 'x');
        break :capture owned;
    };
    defer held.deinit();

    // h is the earlier raw edit; f is the last materialized history row.
    // This is ordinary History, not the separately exposed PiProjection map.
    try t.expectEqualStrings("f", held.leaf.?);
    const expected_ids = [_][]const u8{ "g", "b", "f" };
    try t.expectEqual(expected_ids.len, held.entries.len);
    for (held.entries, expected_ids) |row, expected_id| try t.expectEqualStrings(expected_id, row.id);
    try t.expectEqualStrings("intermediate", held.entries[1].content);
    var byte_view = try inspectJsonl(a, projection_fixture, .{ .leaf = "h" });
    defer byte_view.deinit();
    try t.expectEqualStrings(byte_view.session_id, held.session_id);
    try t.expectEqualStrings(byte_view.name, held.name);
    try t.expectEqualDeep(byte_view.entries, held.entries);

    const native_archive =
        \\{"type":"header","id":"detached-reader-native","cwd":"foreign-metadata","tipId":"m2"}
        \\{"type":"message","id":"m1","parentId":null,"role":"user","content":"root"}
        \\{"type":"message","id":"m2","parentId":"m1","role":"assistant","content":"active"}
        \\{"type":"message","id":"m3","parentId":"m1","role":"assistant","content":"sibling"}
    ;
    var source_active: Source = .{ .bytes = native_archive };
    var active_view = try inspectJsonlFromReader(a, source_active.borrowed(), native_archive.len, .active);
    defer active_view.deinit();
    try t.expectEqual(@as(usize, 2), active_view.entries.len);
    try t.expectEqualStrings("m2", active_view.leaf.?);
    var source_tree: Source = .{ .bytes = native_archive };
    var whole_view = try inspectJsonlFromReader(a, source_tree.borrowed(), native_archive.len, .tree);
    defer whole_view.deinit();
    try t.expectEqual(@as(usize, 3), whole_view.entries.len);
    try t.expectEqualStrings("m2", whole_view.leaf.?);
    try t.expectEqualStrings("sibling", whole_view.entries[2].content);
    var edited_tree: Source = .{ .bytes = projection_fixture };
    try t.expectError(error.TreeRequiresProjection, inspectJsonlFromReader(a, edited_tree.borrowed(), projection_fixture.len, .tree));

    // A syntactically valid prefix is not an archive of the declared length.
    var short: Source = .{ .bytes = projection_fixture };
    try t.expectError(error.ArchiveLengthMismatch, inspectJsonlFromReader(a, short.borrowed(), projection_fixture.len + 1, .active));
    try t.expectEqual(@as(usize, 1), short.eof_checks);
    var interrupted_source: Source = .{ .bytes = projection_fixture, .cancel_after = 7 };
    var canceled_alloc = t.FailingAllocator.init(a, .{});
    try t.expectError(error.Canceled, inspectJsonlFromReader(canceled_alloc.allocator(), interrupted_source.borrowed(), projection_fixture.len, .{ .leaf = "h" }));
    try t.expectEqual(@as(usize, 7), interrupted_source.offset);
    try t.expectEqual(@as(usize, 2), interrupted_source.calls);
    try t.expectEqual(@as(usize, 0), interrupted_source.eof_checks);
    try t.expectEqual(projection_fixture.len + 1, canceled_alloc.allocated_bytes);
    try t.expectEqual(canceled_alloc.allocated_bytes, canceled_alloc.freed_bytes);
    var failed_probe: Source = .{ .bytes = projection_fixture, .fail_eof = true };
    try t.expectError(error.ReadFailed, inspectJsonlFromReader(a, failed_probe.borrowed(), projection_fixture.len, .active));
    try t.expectEqual(projection_fixture.len, failed_probe.offset);
    try t.expectEqual(@as(usize, 1), failed_probe.eof_checks);
    try t.expectEqual(@as(usize, 1), failed_probe.last_request);

    const limit = agent.Session.max_session_bytes;
    var forbidden_allocation = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    var untouched: Source = .{ .bytes = projection_fixture };
    try t.expectError(error.SessionTooLarge, inspectJsonlFromReader(forbidden_allocation.allocator(), untouched.borrowed(), limit + 1, .active));
    try t.expect(!forbidden_allocation.has_induced_failure and untouched.calls == 0);

    // The first two backing allocations pin a nonempty leaf and the bytes.
    // This allocation failure occurs in the old parser after the EOF probe.
    var after_eof_source: Source = .{ .bytes = projection_fixture };
    var after_eof_allocator = t.FailingAllocator.init(a, .{ .fail_index = 2, .resize_fail_index = 0 });
    try t.expectError(error.OutOfMemory, inspectJsonlFromReader(after_eof_allocator.allocator(), after_eof_source.borrowed(), projection_fixture.len, .{ .leaf = "h" }));
    try t.expect(after_eof_allocator.has_induced_failure);
    try t.expectEqual(projection_fixture.len, after_eof_source.offset);
    try t.expectEqual(@as(usize, 1), after_eof_source.eof_checks);
    try t.expectEqual(projection_fixture.len + 1, after_eof_allocator.allocated_bytes);
    try t.expectEqual(after_eof_allocator.allocated_bytes, after_eof_allocator.freed_bytes);
    try t.checkAllAllocationFailures(a, Source.inspectUnderAllocationFaults, .{});
}

test "SDK detached Pi tree reader retains siblings with an empty projected active root" {
    const t = std.testing;
    const a = t.allocator;
    const rows =
        \\{"type":"session","version":3,"id":"pi-empty-root-fixture","cwd":"."}
        \\{"type":"message","id":"root","parentId":null,"message":{"role":"user","content":"prior question"}}
        \\{"type":"message","id":"left","parentId":"root","message":{"role":"assistant","content":"left answer"}}
        \\{"type":"message","id":"right","parentId":"root","message":{"role":"assistant","content":"right answer"}}
    ;
    const metadata_root =
        \\{"type":"model_change","id":"next-model","parentId":null,"provider":"fixture","modelId":"model"}
    ;
    const metadata_child =
        \\{"type":"model_change","id":"next-model","parentId":"right","provider":"fixture","modelId":"model"}
    ;
    const edit =
        \\{"type":"context_edit","id":"edit","parentId":"right","targetId":"root","replacement":{"content":"edited question"}}
    ;
    const empty_archive = rows ++ "\n" ++ metadata_root;
    const ordinary_archive = rows ++ "\n" ++ metadata_child;
    const edited_archive = rows ++ "\n" ++ edit;
    const Source = struct {
        remaining: []const u8,

        fn reader(self: *@This()) ArchiveReader {
            return .{ .context = self, .readFn = read };
        }

        fn read(raw: ?*anyopaque, dest: []u8) ArchiveReader.Error!usize {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const count = @min(@min(dest.len, self.remaining.len), 13);
            @memcpy(dest[0..count], self.remaining[0..count]);
            self.remaining = self.remaining[count..];
            return count;
        }
    };

    var retained = capture: {
        const caller_bytes = try a.dupe(u8, empty_archive);
        defer a.free(caller_bytes);
        var from_active: Source = .{ .remaining = caller_bytes };
        var active_history = try inspectJsonlFromReader(a, from_active.reader(), caller_bytes.len, .active);
        defer active_history.deinit();
        try t.expect(active_history.leaf == null and active_history.entries.len == 0);

        var from_leaf: Source = .{ .remaining = caller_bytes };
        var selected_history = try inspectJsonlFromReader(a, from_leaf.reader(), caller_bytes.len, .{ .leaf = "left" });
        defer selected_history.deinit();
        try t.expectEqualStrings("left", selected_history.leaf.?);
        try t.expectEqual(@as(usize, 2), selected_history.entries.len);
        try t.expectEqualStrings("root", selected_history.entries[0].id);
        try t.expectEqualStrings("left answer", selected_history.entries[1].content);

        var from_tree: Source = .{ .remaining = caller_bytes };
        const owned_tree = try inspectJsonlFromReader(a, from_tree.reader(), caller_bytes.len, .tree);
        @memset(caller_bytes, 'x');
        break :capture owned_tree;
    };
    defer retained.deinit();
    try t.expect(retained.leaf == null);
    try t.expectEqual(@as(usize, 3), retained.entries.len);
    for (retained.entries, [_][]const u8{ "root", "left", "right" }) |row, id| try t.expectEqualStrings(id, row.id);
    try t.expect(retained.entries[0].parent_id == null);
    try t.expectEqualStrings("root", retained.entries[1].parent_id.?);
    try t.expectEqualStrings("root", retained.entries[2].parent_id.?);
    try t.expectEqualStrings("left answer", retained.entries[1].content);
    try t.expectEqualStrings("right answer", retained.entries[2].content);

    var ordinary = try inspectJsonl(a, ordinary_archive, .tree);
    defer ordinary.deinit();
    try t.expectEqualStrings("right", ordinary.leaf.?);
    try t.expectEqualDeep(retained.entries, ordinary.entries);

    var from_edited: Source = .{ .remaining = edited_archive };
    try t.expectError(error.TreeRequiresProjection, inspectJsonlFromReader(a, from_edited.reader(), edited_archive.len, .tree));

    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "pi-tree-refusal-keeps-owner" });
    defer live.deinit();
    _ = try live.store.session.appendMessage(null, "user", "held original", null, null);
    const before = try live.checkpointActiveHistory();
    var from_import: Source = .{ .remaining = empty_archive };
    try t.expectError(error.NoActiveMessage, live.importJsonlFromReader(from_import.reader(), empty_archive.len, .tree));
    try t.expectEqualDeep(before, try live.checkpointActiveHistory());
    var unchanged = try live.getMessages(a);
    defer unchanged.deinit();
    try t.expectEqual(@as(usize, 1), unchanged.entries.len);
    try t.expectEqualStrings("held original", unchanged.entries[0].content);
    try t.expect(live.store.path == null and mock.index == 0);
}

test "limited search callbacks report an actual extra hit without leaking it into history" {
    const t = std.testing;
    const a = t.allocator;
    const Observer = struct {
        hits: usize = 0,

        fn receive(raw: ?*anyopaque, event: Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (event.search_details) |details| {
                std.debug.assert(event.kind == .tool_result and std.mem.eql(u8, event.tool_name, "grep"));
                self.hits += details.matchLimitReached.?;
            }
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "sample.txt", .data = "hit first\nother\nhit omitted\n" });
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const home = buf[0..try tmp.dir.realPath(t.io, &buf)];
    var mock = try ai.mock.MockModel.loadFromJson(a,
        \\[{"expect":{"tools":["grep"]},"tool_calls":[{"id":"g","name":"grep","arguments":{"path":"~/sample.txt","pattern":"hit","limit":1}}]},
        \\ {"content":"done","expect":{"last_contains":"Result limit reached","last_is_error":false}}]
    );
    defer mock.deinit(a);
    var session = try createAgentSession(a, t.io, .{ .client = mock.client(), .tools = &.{.grep}, .tool_home = home });
    defer session.deinit();
    var observer = Observer{};
    var answer = try session.prompt("find", .{ .context = &observer, .receive = Observer.receive });
    defer answer.deinit(a);
    try t.expectEqual(1, observer.hits);
    var history = try session.getMessages(a);
    defer history.deinit();
    try t.expectEqual(4, history.entries.len);
    const content = history.entries[2].content;
    try t.expect(std.mem.indexOf(u8, content, "hit first") != null);
    try t.expect(std.mem.indexOf(u8, content, "omitted") == null);
    try t.expect(std.mem.indexOf(u8, content, "matchLimitReached") == null);
}

test "Pi tree navigation keeps inactive branches, returns owned drafts and isolates an empty root" {
    const t = std.testing;
    const a = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var mock = try ai.mock.MockModel.loadFromJson(a,
        \\[{"content":"one","expect":{"roles":["system","user"]}},
        \\ {"content":"two","expect":{"roles":["system","user","assistant","user"]}},
        \\ {"content":"other","expect":{"roles":["system","user"],"last_contains":"fresh"}}]
    );
    defer mock.deinit(a);
    const opts = Options{ .client = mock.client(), .id = "navigation", .directory = dir };
    var retained: TreeNavigation = blk: {
        var session = try createAgentSession(a, io, opts);
        defer session.deinit();
        var first = try session.prompt("start", null);
        defer first.deinit(a);
        var second = try session.prompt("edit this", null);
        defer second.deinit(a);
        var stale = try createAgentSession(a, io, opts);
        defer stale.deinit();
        try t.expectError(error.UnknownEntry, session.navigateTree(a, "missing"));
        var preview = try session.previewTreeNavigation(a, "m3");
        defer preview.deinit();
        try t.expectEqualStrings("m4", session.state().active_leaf.?);
        try t.expectEqualStrings("m2", preview.common_ancestor.?);
        try t.expectEqual(2, preview.leaving_ids.len);
        try t.expectEqualStrings("m3", preview.leaving_ids[0]);
        try t.expectEqualStrings("m4", preview.leaving_ids[1]);
        var edit = try session.navigateTree(a, "m3");
        errdefer edit.deinit();
        try t.expectEqualStrings("m2", session.state().active_leaf.?);
        try t.expectEqualStrings("edit this", edit.editor_text.?);
        try t.expectError(error.SessionChanged, stale.navigateTree(a, "m1"));
        try t.expectEqualStrings("m4", stale.state().active_leaf.?);

        // Parent is already active but the user still needs the editor text.
        var repeat = try session.navigateTree(a, "m3");
        defer repeat.deinit();
        try t.expectEqualStrings("edit this", repeat.editor_text.?);
        try t.expectEqual(0, repeat.leaving_ids.len);
        try session.sendCustomMessage(.{ .custom_type = "private", .content = "/new", .display = false });
        var note = try session.navigateTree(a, "m5");
        defer note.deinit();
        try t.expect(note.custom_display == false);
        try t.expectEqualStrings("/new", note.editor_text.?);
        try t.expectEqualStrings("m2", session.state().active_leaf.?);
        var same = try session.navigateTree(a, "m2");
        defer same.deinit();
        try t.expect(same.editor_text == null and same.leaving_ids.len == 0);
        var root = try session.navigateTree(a, "m1");
        defer root.deinit();
        try t.expectEqualStrings("start", root.editor_text.?);
        try t.expect(root.new_leaf == null and root.common_ancestor == null);
        try t.expect(session.state().active_leaf == null);
        try t.expect((try session.getLeafEntry(a)) == null);
        try t.expectEqual(5, try session.getEntryCount());
        try t.expectError(error.NoActiveMessage, session.exportTreeJsonl(a));
        const active = try session.exportJsonl(a);
        defer a.free(active);
        try t.expect(std.mem.indexOf(u8, active, "edit this") == null);
        try t.expect(std.mem.indexOf(u8, active, "/new") == null);
        break :blk edit;
    };
    defer retained.deinit();
    try t.expectEqualStrings("edit this", retained.editor_text.?);
    try t.expectEqualStrings("m3", retained.target_id);
    try t.expectEqualStrings("m4", retained.previous_leaf.?);
    try t.expectEqualStrings("m2", retained.new_leaf.?);
    var reopened = try createAgentSession(a, io, opts);
    defer reopened.deinit();
    var view = try reopened.getTree(a);
    defer view.deinit();
    try t.expect(view.tip == null);
    for (view.entries) |e| try t.expect(!e.active and !e.onActivePath);
    try t.expectEqual(5, view.entries.len);
    var again = try reopened.prompt("fresh", null);
    defer again.deinit(a);
    try t.expectEqualStrings("other", again.final_text);
    var back = try reopened.navigateTree(a, "m4");
    defer back.deinit();
    try t.expect(back.editor_text == null and back.common_ancestor == null);
    try t.expectEqual(2, back.leaving_ids.len);
    try t.expectEqualStrings("m6", back.leaving_ids[0]);
    try t.expectEqualStrings("m7", back.leaving_ids[1]);
    try t.expectEqualStrings("m4", reopened.state().active_leaf.?);
    try t.expectEqual(7, try reopened.getEntryCount());
}

test "SDK prepared navigation keeps true noops and failed reviews from moving sibling branches" {
    const t = std.testing;
    const a = t.allocator;
    const Events = struct {
        moves: usize = 0,

        fn lifecycle(_: ?*anyopaque, _: NativeLifecycleEvent) void {}

        fn changed(raw: ?*anyopaque, event: NativeSessionChange) void {
            const marks: *@This() = @ptrCast(@alignCast(raw.?));
            if (event == .tree_moved) marks.moves += 1;
        }
    };
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var marked: Events = .{};
    var failures = t.FailingAllocator.init(a, .{});
    var owner = try createAgentSession(failures.allocator(), t.io, .{
        .client = mock.client(),
        .id = "prepared-current-noop",
        .native_extension = .{
            .id = "tree.fixture",
            .manifest = "{\"id\":\"tree.fixture\",\"version\":2,\"capabilities\":[\"lifecycle\",\"session-transitions\"]}",
            .context = &marked,
            .receive = Events.lifecycle,
            .observe_session = Events.changed,
        },
    });
    defer owner.deinit();
    const stored = &owner.store.session;
    _ = try stored.appendMessage(null, "user", "shared", null, null);
    _ = try stored.appendMessage("m1", "assistant", "left", null, null);
    _ = try stored.appendMessage("m1", "assistant", "right", null, null);
    _ = try stored.appendMessage("m2", "user", "inactive left draft", null, null);
    try owner.selectLeaf("m2");
    marked.moves = 0;

    var no_change = try owner.prepareTreeNavigation(a, "m2");
    defer no_change.deinit();
    const checkpoint = try owner.checkpointActiveHistory();
    try t.expectEqualDeep(checkpoint, no_change.origin);
    try t.expect(no_change.preview.editor_text == null and no_change.preview.leaving_ids.len == 0);
    try owner.selectLeaf("m2");
    try t.expectError(error.UnknownEntry, owner.prepareTreeNavigation(a, "missing"));
    try t.expectError(error.UnknownEntry, owner.selectLeaf("missing"));
    const too_long = try a.alloc(u8, PreparedTreeInputs.max_identifier_bytes + 1);
    defer a.free(too_long);
    @memset(too_long, 'x');
    try t.expectError(error.PreparedTreeNavigationLimit, owner.prepareTreeNavigation(a, too_long));
    stored.dirty = false;
    try owner.commitPreparedTreeNavigation(&no_change);
    try owner.commitPreparedTreeNavigation(&no_change);
    try t.expect(!stored.dirty and marked.moves == 0);
    var legacy = try owner.navigateTree(a, "m2");
    defer legacy.deinit();
    try t.expect(!stored.dirty and marked.moves == 0);
    try t.expect(legacy.matchesReview(&no_change.preview));

    var choice = try owner.prepareTreeNavigation(a, "m3");
    defer choice.deinit();
    try t.expectEqual(@as(usize, 1), choice.preview.leaving_ids.len);
    try t.expectEqualStrings("m2", choice.preview.leaving_ids[0]);
    const original_json = try stored.toJsonl(a);
    defer a.free(original_json);
    {
        const actual_destination = choice.preview.new_leaf;
        choice.preview.new_leaf = "m4";
        defer choice.preview.new_leaf = actual_destination;
        try t.expectError(error.StalePreparedTreeNavigation, owner.commitPreparedTreeNavigation(&choice));
    }
    {
        const failure_after = failures.fail_index;
        failures.fail_index = failures.alloc_index;
        defer failures.fail_index = failure_after;
        try t.expectError(error.OutOfMemory, owner.commitPreparedTreeNavigation(&choice));
    }
    try t.expect(failures.has_induced_failure and marked.moves == 0 and !stored.dirty);
    const after_failure = try stored.toJsonl(a);
    defer a.free(after_failure);
    try t.expectEqualStrings(original_json, after_failure);
    try t.expectEqualStrings("m2", owner.state().active_leaf.?);

    try owner.commitPreparedTreeNavigation(&choice);
    try t.expectEqualStrings("m3", owner.state().active_leaf.?);
    try t.expectEqual(@as(usize, 1), marked.moves);
    try t.expectEqual(@as(usize, 4), try owner.getEntryCount());
    try t.expectEqualStrings("inactive left draft", stored.entry("m4").?.content);
    try t.expectError(error.StalePreparedTreeNavigation, owner.commitPreparedTreeNavigation(&choice));
    try t.expect(mock.index == 0 and owner.store.path == null);
}

test "SDK pathless same-parent navigation returns an owned draft without reselecting the leaf" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var faults = t.FailingAllocator.init(a, .{});

    var drafts = capture: {
        var live = try createAgentSession(faults.allocator(), t.io, .{
            .client = mock.client(),
            .id = "pathless-same-parent",
            .tools = &.{},
        });
        defer live.deinit();
        const stored = &live.store.session;
        _ = try stored.append(.{ .id = "", .parent_id = null, .role = "custom", .custom_type = "fixture.root", .display = true, .content = "" });
        _ = try stored.appendMessage("m1", "assistant", "selected parent", null, null);
        _ = try stored.appendMessage("m2", "user", "draft at the already selected parent", null, null);
        _ = try stored.appendMessage("m1", "assistant", "inactive sibling", null, null);

        try t.expect(try live.selectEmptyRootAtCheckpoint(try live.checkpointActiveHistory()));
        const empty = try live.checkpointActiveHistory();
        const next_id = stored.next_seq;
        stored.dirty = false;
        var at_root = try live.navigateTree(a, "m1");
        errdefer at_root.deinit();
        try t.expect(at_root.previous_leaf == null and at_root.new_leaf == null and at_root.leaving_ids.len == 0);
        try t.expectEqual(@as(?bool, true), at_root.custom_display);
        try t.expectEqualStrings("", at_root.editor_text.?);
        try t.expect(!stored.dirty and stored.tip_id == null);
        var root_review = try live.prepareTreeNavigation(a, "m1");
        defer root_review.deinit();
        try t.expectEqualStrings(at_root.editor_text.?, root_review.preview.editor_text.?);
        try live.commitPreparedTreeNavigation(&root_review);
        try t.expect(!stored.dirty and stored.tip_id == null);
        try t.expectEqualDeep(empty, try live.checkpointActiveHistory());

        try live.selectLeaf("m2");
        const parent = try live.checkpointActiveHistory();
        const selected_storage = stored.tip_id.?.ptr;
        stored.dirty = false;

        var at_parent = allocator_control: {
            // Result ownership uses a different allocator from the Store.
            // Only a real selection may touch the latter at this boundary.
            const owner_allocations = faults.alloc_index;
            const old_fail_index = faults.fail_index;
            faults.fail_index = owner_allocations;
            defer faults.fail_index = old_fail_index;
            var draft = try live.navigateTree(a, "m3");
            errdefer draft.deinit();
            try t.expectEqual(owner_allocations, faults.alloc_index);
            try t.expect(!faults.has_induced_failure);
            try t.expectEqualStrings("m2", draft.previous_leaf.?);
            try t.expectEqualStrings("m2", draft.new_leaf.?);
            try t.expectEqual(@as(usize, 0), draft.leaving_ids.len);
            try t.expectError(error.OutOfMemory, live.navigateTree(a, "m4"));
            try t.expect(faults.has_induced_failure);
            break :allocator_control draft;
        };
        errdefer at_parent.deinit();
        try t.expect(!stored.dirty and stored.tip_id.?.ptr == selected_storage);
        try t.expectEqual(next_id, stored.next_seq);
        try t.expectEqualDeep(parent, try live.checkpointActiveHistory());

        var reviewed = try live.prepareTreeNavigation(a, "m3");
        defer reviewed.deinit();
        try t.expectEqualStrings(at_parent.editor_text.?, reviewed.preview.editor_text.?);
        try live.commitPreparedTreeNavigation(&reviewed);
        try t.expect(!stored.dirty and stored.tip_id.?.ptr == selected_storage);
        try t.expectEqualDeep(parent, try live.checkpointActiveHistory());

        var changed = try live.navigateTree(a, "m4");
        defer changed.deinit();
        try t.expect(changed.editor_text == null and stored.dirty);
        try t.expectEqualStrings("m4", live.state().active_leaf.?);
        try t.expectError(error.StalePreparedTreeNavigation, live.commitPreparedTreeNavigation(&reviewed));
        try t.expectEqual(next_id, stored.next_seq);
        try t.expectEqual(@as(usize, 4), try live.getEntryCount());
        try t.expectEqualStrings("draft at the already selected parent", stored.entry("m3").?.content);
        try t.expect(live.store.path == null and live.pending() == 0);
        break :capture .{ .root = at_root, .parent = at_parent };
    };
    defer drafts.root.deinit();
    defer drafts.parent.deinit();
    try t.expectEqualStrings("", drafts.root.editor_text.?);
    try t.expectEqualStrings("draft at the already selected parent", drafts.parent.editor_text.?);
    try t.expectEqual(@as(usize, 0), mock.index);
}

test "SDK persisted prepared tree navigation rolls back a stale save and reopens both siblings" {
    const t = std.testing;
    const a = t.allocator;
    const PersistedPreparedFixtureTrace = struct {
        attempts: usize = 0,
        moves: usize = 0,
        unexpected: bool = false,

        fn lifecycle(_: ?*anyopaque, _: NativeLifecycleEvent) void {}

        fn preflight(raw: ?*anyopaque, op: NativeSessionOperation) NativeSessionDecision {
            const trace: *@This() = @ptrCast(@alignCast(raw.?));
            if (op != .tree) {
                trace.unexpected = true;
                return .refuse;
            }
            trace.attempts += 1;
            return .permit;
        }

        fn observe(raw: ?*anyopaque, event: NativeSessionChange) void {
            const trace: *@This() = @ptrCast(@alignCast(raw.?));
            if (event == .tree_moved) {
                trace.moves += 1;
            } else {
                trace.unexpected = true;
            }
        }

        fn attached(trace: *@This()) NativeExtension {
            return .{
                .id = "persisted-prepared-fixture",
                .manifest = "{\"version\":2,\"id\":\"persisted-prepared-fixture\",\"capabilities\":[\"lifecycle\",\"session-preflight\",\"session-transitions\"]}",
                .context = trace,
                .receive = lifecycle,
                .before_session_transition = preflight,
                .observe_session = observe,
            };
        }

        fn siblings(owner: *const AgentSession, root: []const u8, left: []const u8, right: []const u8) !void {
            const tree = &owner.store.session;
            try t.expectEqual(@as(usize, 3), tree.entries.items.len);
            try t.expect(tree.entry(root).?.parent_id == null);
            try t.expectEqualStrings(root, tree.entry(left).?.parent_id.?);
            try t.expectEqualStrings(root, tree.entry(right).?.parent_id.?);
            try t.expectEqualStrings("left reply", tree.entry(left).?.content);
            try t.expectEqualStrings("right reply", tree.entry(right).?.content);
        }
    };

    var fixture_dir = t.tmpDir(.{});
    defer fixture_dir.cleanup();
    var dir_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const directory = dir_buf[0..try fixture_dir.dir.realPath(t.io, &dir_buf)];
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    const options: Options = .{
        .client = mock.client(),
        .id = "persisted-prepared-tree",
        .cwd = directory,
        .directory = directory,
    };
    var stale_trace: PersistedPreparedFixtureTrace = .{};
    var stale_options = options;
    stale_options.native_extension = stale_trace.attached();
    var stale = try createAgentSession(a, t.io, stale_options);
    defer stale.deinit();
    const stored = &stale.store.session;
    try stored.setName("first owned tree");
    const root = try stored.appendMessage(null, "user", "shared parent", null, null);
    const right = try stored.append(.{ .id = "", .parent_id = root, .role = "assistant", .content = "right reply", .usage = .{ .input = 29, .output = 1 } });
    const left = try stored.append(.{ .id = "", .parent_id = root, .role = "assistant", .content = "left reply", .usage = .{ .input = 11, .output = 2 } });
    try t.expectEqualStrings("m3", left);
    try stale.store.save(t.io);
    const basename = std.fs.path.basename(stale.state().session_file.?);

    // Admit one fictional standalone original receipt beyond the selected
    // row. Losing selected on rollback would now change the warm total.
    var tail = try std.json.parseFromSlice(std.json.Value, a, "{\"type\":\"usage\",\"id\":\"tail\",\"parentId\":\"m3\",\"usage\":{\"input\":5,\"output\":0}}", .{});
    defer tail.deinit();
    const original_cursor = try stored.originalActiveCursor();
    const with_tail = try stored.capturePiOriginal(original_cursor, tail.value, "usage");
    stored.retainOriginalActiveCursor(with_tail);
    const held_selection = stored.original_usage.selected;
    try t.expect(held_selection != null);
    const warm = try stale.originalActiveUsageEvidence();
    const physical = try stale.activeUsageEvidence();
    try t.expect(warm.lineage_complete);
    try t.expectEqual(@as(?u64, 16), warm.recorded.input.subtotal.tokens);
    try t.expectEqual(@as(?u64, 11), physical.input.subtotal.tokens);

    var reviewed = try stale.prepareTreeNavigation(a, right);
    defer reviewed.deinit();
    try t.expectEqualStrings(left, reviewed.preview.previous_leaf.?);
    try t.expectEqualStrings(right, reviewed.preview.new_leaf.?);
    try t.expect(reviewed.preview.editor_text == null and !stored.dirty and stale.store.exists);
    try t.expectEqual(@as(usize, 0), stale_trace.attempts);
    const old_dirty = stored.dirty;
    const old_hash = stored.saved_hash;
    const old_tree = try stored.toJsonl(a);
    defer a.free(old_tree);

    var writer = try createAgentSession(a, t.io, options);
    defer writer.deinit();
    try writer.setSessionName("new writer title");
    const winning_bytes = try fixture_dir.dir.readFileAlloc(t.io, basename, a, .limited(64 * 1024));
    defer a.free(winning_bytes);
    try t.expect(!std.mem.eql(u8, old_tree, winning_bytes));

    // The reviewed shape is still current in memory. The existing Store
    // discovers the other owner's actual saved bytes only at commit.
    try t.expectError(error.SessionChanged, stale.commitPreparedTreeNavigation(&reviewed));
    try t.expectEqual(@as(usize, 1), stale_trace.attempts);
    try t.expect(stale_trace.moves == 0 and !stale_trace.unexpected);
    try t.expectEqualStrings(left, stale.state().active_leaf.?);
    try t.expectEqual(old_dirty, stored.dirty);
    try t.expectEqualDeep(old_hash, stored.saved_hash);
    try t.expectEqualDeep(held_selection, stored.original_usage.selected);
    try t.expectEqualDeep(warm, try stale.originalActiveUsageEvidence());
    try t.expectEqualDeep(physical, try stale.activeUsageEvidence());
    try t.expectEqualDeep(reviewed.origin, try stale.checkpointActiveHistory());
    try PersistedPreparedFixtureTrace.siblings(&stale, root, left, right);

    const rolled_back = try stored.toJsonl(a);
    defer a.free(rolled_back);
    try t.expectEqualStrings(old_tree, rolled_back);
    const after_refusal = try fixture_dir.dir.readFileAlloc(t.io, basename, a, .limited(64 * 1024));
    defer a.free(after_refusal);
    try t.expectEqualStrings(winning_bytes, after_refusal);

    var current_trace: PersistedPreparedFixtureTrace = .{};
    var current_options = options;
    current_options.native_extension = current_trace.attached();
    var current_owner = try createAgentSession(a, t.io, current_options);
    defer current_owner.deinit();
    try t.expectEqualStrings("new writer title", current_owner.store.session.name);
    try t.expectEqualStrings(left, current_owner.state().active_leaf.?);
    try PersistedPreparedFixtureTrace.siblings(&current_owner, root, left, right);
    try t.expect(!(try current_owner.originalActiveUsageEvidence()).lineage_complete);
    var current_plan = try current_owner.prepareTreeNavigation(a, right);
    defer current_plan.deinit();
    try t.expectEqual(@as(usize, 0), current_trace.attempts);
    try current_owner.commitPreparedTreeNavigation(&current_plan);
    try t.expectEqual(@as(usize, 1), current_trace.attempts);
    try t.expectEqual(@as(usize, 1), current_trace.moves);
    try t.expect(!current_trace.unexpected and !current_owner.store.session.dirty);

    var reopened = try createAgentSession(a, t.io, options);
    defer reopened.deinit();
    try t.expectEqualStrings(right, reopened.state().active_leaf.?);
    try t.expectEqualStrings("new writer title", reopened.store.session.name);
    try PersistedPreparedFixtureTrace.siblings(&reopened, root, left, right);
    try t.expectEqual(@as(?u64, 29), (try reopened.activeUsageEvidence()).input.subtotal.tokens);
    try t.expectEqual(@as(?u64, 11), (try reopened.branchUsageEvidence(.{ .entry = left })).input.subtotal.tokens);
    try t.expect(!(try reopened.originalActiveUsageEvidence()).lineage_complete);
    try t.expectEqual(@as(usize, 0), mock.index);
}

test "SDK prepared navigation refuses foreign, reselected and replaced trees using the existing history owner" {
    const t = std.testing;
    const a = t.allocator;
    const Seed = struct {
        fn branch(owner: *AgentSession, original_root: []const u8) !void {
            const stored = &owner.store.session;
            _ = try stored.appendMessage(null, "user", original_root, null, null);
            _ = try stored.appendMessage("m1", "assistant", "common left", null, null);
            _ = try stored.appendMessage("m1", "assistant", "right sibling", null, null);
            try owner.selectLeaf("m2");
        }
    };
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var failures = t.FailingAllocator.init(a, .{});
    var first = try createAgentSession(failures.allocator(), t.io, .{ .client = mock.client(), .id = "same-prepared-owner-label" });
    defer first.deinit();
    var foreign = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "same-prepared-owner-label" });
    defer foreign.deinit();
    try Seed.branch(&first, "owned root draft");
    try Seed.branch(&foreign, "another owner's draft");
    _ = try foreign.checkpointActiveHistory();
    var stale = try first.prepareTreeNavigation(a, "m1");
    defer stale.deinit();
    try t.expectEqualStrings("owned root draft", stale.preview.editor_text.?);
    try t.expect(stale.preview.new_leaf == null);
    try t.expectError(error.StalePreparedTreeNavigation, foreign.commitPreparedTreeNavigation(&stale));
    try t.expectEqualStrings("m2", foreign.state().active_leaf.?);

    try first.selectLeaf("m3");
    try first.selectLeaf("m2");
    {
        const failure_after = failures.fail_index;
        failures.fail_index = failures.alloc_index;
        defer failures.fail_index = failure_after;
        try t.expectError(error.StalePreparedTreeNavigation, first.commitPreparedTreeNavigation(&stale));
    }
    try t.expect(!failures.has_induced_failure);
    var before_swap = try first.prepareTreeNavigation(a, "m1");
    defer before_swap.deinit();
    try first.cloneSession();
    try t.expectEqual(@as(usize, 3), try first.getEntryCount());
    try t.expectEqualStrings("m2", first.state().active_leaf.?);
    try t.expectError(error.StalePreparedTreeNavigation, first.commitPreparedTreeNavigation(&before_swap));

    var before_retry = try first.prepareTreeNavigation(a, "m1");
    defer before_retry.deinit();
    const stored = &first.store.session;
    const pending = stored.beforeInput();
    _ = try stored.appendMessage(stored.lastEntryId(), "user", "unaccepted input", null, null);
    stored.discardRejectedInput(pending);
    try t.expectEqual(before_retry.origin.rows_before, stored.entries.items.len);
    try t.expectEqual(before_retry.origin.stamp, (try first.checkpointActiveHistory()).stamp);
    try t.expectError(error.StalePreparedTreeNavigation, first.commitPreparedTreeNavigation(&before_retry));

    var before_copy = try first.prepareTreeNavigation(a, "m1");
    defer before_copy.deinit();
    try first.copyBranch(.active);
    try t.expectEqualStrings("m2", first.state().active_leaf.?);
    try t.expect(stored.entry("m3") == null);
    try t.expectError(error.StalePreparedTreeNavigation, first.commitPreparedTreeNavigation(&before_copy));
    var root = try first.prepareTreeNavigation(a, "m1");
    defer root.deinit();
    try first.commitPreparedTreeNavigation(&root);
    try t.expect(first.state().active_leaf == null);
    try t.expectEqual(@as(usize, 2), try first.getEntryCount());
    try t.expectEqualStrings("owned root draft", root.preview.editor_text.?);
    try t.expect(mock.index == 0 and first.store.path == null and foreign.store.path == null);
}

test "SDK exact stored branch comparison counts same ancestor split and explicit empty paths" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var failures = t.FailingAllocator.init(a, .{});
    var live = try createAgentSession(failures.allocator(), t.io, .{ .client = mock.client(), .id = "physical-branch-comparison" });
    defer live.deinit();
    const tree = &live.store.session;
    const root = try tree.appendMessage(null, "user", "identical fixture text", null, null);
    const junction = try tree.appendMessage(root, "assistant", "shared fixture", null, null);
    const left = try tree.appendMessage(junction, "user", "identical fixture text", null, null);
    const right = try tree.appendMessage(junction, "user", "identical fixture text", null, null);
    const deeper = try tree.appendMessage(left, "assistant", "owned descendant", null, null);
    const separate = try tree.appendMessage(null, "user", "identical fixture text", null, null);
    try live.selectLeaf(left);
    tree.dirty = false;
    const origin = try live.checkpointActiveHistory();
    const before = try tree.toJsonl(a);
    defer a.free(before);

    {
        const original_failure_index = failures.fail_index;
        failures.fail_index = failures.alloc_index;
        defer failures.fail_index = original_failure_index;
        try t.expectEqualDeep(StoredBranchComparison{ .shared_prefix_rows = 3, .active_only_rows = 0, .target_only_rows = 0 }, try live.compareActiveStoredBranch(origin, left));
        try t.expectEqualDeep(StoredBranchComparison{ .shared_prefix_rows = 1, .active_only_rows = 2, .target_only_rows = 0 }, try live.compareActiveStoredBranch(origin, root));
        try t.expectEqualDeep(StoredBranchComparison{ .shared_prefix_rows = 2, .active_only_rows = 1, .target_only_rows = 1 }, try live.compareActiveStoredBranch(origin, right));
        try t.expectEqualDeep(StoredBranchComparison{ .shared_prefix_rows = 3, .active_only_rows = 0, .target_only_rows = 1 }, try live.compareActiveStoredBranch(origin, deeper));
        try t.expectEqualDeep(StoredBranchComparison{ .shared_prefix_rows = 0, .active_only_rows = 3, .target_only_rows = 1 }, try live.compareActiveStoredBranch(origin, separate));
        try t.expectError(error.UnknownEntry, live.compareActiveStoredBranch(origin, ""));
        try t.expectError(error.UnknownEntry, live.compareActiveStoredBranch(origin, "M4"));
    }
    const after = try tree.toJsonl(a);
    defer a.free(after);
    try t.expectEqualStrings(before, after);
    try t.expectEqualDeep(origin, try live.checkpointActiveHistory());
    try t.expectEqualStrings(left, live.state().active_leaf.?);
    try t.expect(!tree.dirty);

    // Use the existing explicit navigation action only to stage an empty
    // current root. Comparison itself must not select the held right leaf.
    var legacy = try live.navigateTree(a, root);
    defer legacy.deinit();
    try t.expect(legacy.new_leaf == null);
    const empty = try live.checkpointActiveHistory();
    try t.expect(empty.ordinal == null and empty.rows_before == 6);
    try t.expectEqualDeep(StoredBranchComparison{ .shared_prefix_rows = 0, .active_only_rows = 0, .target_only_rows = 3 }, try live.compareActiveStoredBranch(empty, right));
    try t.expect(live.state().active_leaf == null and live.store.path == null and mock.index == 0);
    try t.expectEqual(@as(usize, 6), try live.getEntryCount());
}

test "SDK stored branch comparison rejects partial current cursors foreign owners and reselection" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    const options: Options = .{ .client = mock.client(), .id = "matching-owner-shape" };
    var live = try createAgentSession(a, t.io, options);
    defer live.deinit();
    var foreign = try createAgentSession(a, t.io, options);
    defer foreign.deinit();

    const tree = &live.store.session;
    const root = try tree.appendMessage(null, "user", "root fixture", null, null);
    const page_start = try live.checkpointActiveHistory();
    const left = try tree.appendMessage(root, "user", "left fixture", null, null);
    const right = try tree.appendMessage(root, "user", "right fixture", null, null);
    try tree.setTip(left);
    const current = try live.checkpointActiveHistory();
    var page = try live.getActiveHistoryPage(a, page_start, .{ .max_rows = 8, .max_copy_bytes = 1024 });
    defer page.deinit();
    try t.expectEqual(current.stamp, page.continuation.stamp);
    try t.expectEqual(current.ordinal, page.continuation.ordinal);
    try t.expectEqual(@as(usize, 2), page.continuation.rows_before);
    try t.expectEqual(@as(usize, 3), current.rows_before);
    try t.expectError(error.StaleActiveHistoryCheckpoint, live.compareActiveStoredBranch(page.continuation, right));
    var wrong_tip = current;
    wrong_tip.ordinal = null;
    try t.expectError(error.StaleActiveHistoryCheckpoint, live.compareActiveStoredBranch(wrong_tip, right));
    {
        const corrupt = &tree.entries.items[tree.index.get(right).?];
        const parent = corrupt.parent_id;
        corrupt.parent_id = right;
        defer corrupt.parent_id = parent;
        try t.expectError(error.InvalidSession, live.compareActiveStoredBranch(current, right));
    }

    const other = &foreign.store.session;
    const other_root = try other.appendMessage(null, "user", "root fixture", null, null);
    const other_left = try other.appendMessage(other_root, "user", "left fixture", null, null);
    _ = try other.appendMessage(other_root, "user", "right fixture", null, null);
    try other.setTip(other_left);
    const other_boundary = try foreign.checkpointActiveHistory();
    try t.expectEqual(current.ordinal, other_boundary.ordinal);
    try t.expectEqual(current.rows_before, other_boundary.rows_before);
    try t.expectError(error.StaleActiveHistoryCheckpoint, foreign.compareActiveStoredBranch(current, right));
    try t.expectEqualDeep(other_boundary, try foreign.checkpointActiveHistory());

    {
        live.running = true;
        defer live.running = false;
        try t.expectError(error.AgentBusy, live.compareActiveStoredBranch(current, right));
    }
    try live.queue.push(.steer, "untouched draft", false);
    const queued = live.inspectPendingQueue(null).?;
    try t.expectError(error.PendingMessages, live.compareActiveStoredBranch(current, right));
    try t.expectEqualDeep(queued, live.inspectPendingQueue(null).?);
    try live.clearQueue();
    try t.expectEqualDeep(current, try live.checkpointActiveHistory());
    try t.expectEqualStrings(left, live.state().active_leaf.?);

    try live.selectLeaf(right);
    try live.selectLeaf(left);
    try t.expectError(error.StaleActiveHistoryCheckpoint, live.compareActiveStoredBranch(current, right));
    const fresh = try live.checkpointActiveHistory();
    try t.expectEqualDeep(StoredBranchComparison{ .shared_prefix_rows = 1, .active_only_rows = 1, .target_only_rows = 1 }, try live.compareActiveStoredBranch(fresh, right));
    try t.expectEqual(@as(usize, 0), mock.index);
}

test "SDK stored branch comparison limits each checked ancestry and ignores unrelated deep rows" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "comparison-path-bounds" });
    defer live.deinit();

    const cap = StoredBranchComparison.maximum_rows_per_ancestry;
    const tree = &live.store.session;
    const root = try tree.appendMessage(null, "user", "root", null, null);
    for (1..cap) |_| _ = try tree.appendMessage(tree.lastEntryId(), "user", "bounded", null, null);
    const exact_limit = tree.entries.items[cap - 1].id;
    const short = try tree.appendMessage(root, "user", "short sibling", null, null);
    const selected_short = try live.checkpointActiveHistory();
    try t.expectEqual(cap + 1, selected_short.rows_before);
    try t.expectEqualDeep(StoredBranchComparison{ .shared_prefix_rows = 1, .active_only_rows = 1, .target_only_rows = cap - 1 }, try live.compareActiveStoredBranch(selected_short, exact_limit));

    const over_limit = try tree.appendMessage(exact_limit, "user", "beyond bound", null, null);
    const selected_long = try live.checkpointActiveHistory();
    try t.expectError(error.StoredBranchComparisonLimit, live.compareActiveStoredBranch(selected_long, short));
    try t.expectEqualDeep(selected_long, try live.checkpointActiveHistory());
    try t.expectEqualStrings(over_limit, live.state().active_leaf.?);
    try live.selectLeaf(short);
    const fresh_short = try live.checkpointActiveHistory();
    try t.expectError(error.StoredBranchComparisonLimit, live.compareActiveStoredBranch(fresh_short, over_limit));
    try t.expectEqualDeep(StoredBranchComparison{ .shared_prefix_rows = 1, .active_only_rows = 1, .target_only_rows = 0 }, try live.compareActiveStoredBranch(fresh_short, root));
    try t.expectEqualStrings(short, live.state().active_leaf.?);
    try t.expectEqualDeep(fresh_short, try live.checkpointActiveHistory());
    try t.expect(live.store.path == null and mock.index == 0);
}

const EmptyRootCheckpointFixture = struct {
    moves: usize = 0,
    other: usize = 0,

    fn lifecycle(_: ?*anyopaque, _: NativeLifecycleEvent) void {}

    fn change(raw: ?*anyopaque, event: NativeSessionChange) void {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        if (event == .tree_moved) self.moves += 1 else self.other += 1;
    }

    fn extension(self: *@This()) NativeExtension {
        return .{
            .id = "empty-root.fixture",
            .manifest = "{\"id\":\"empty-root.fixture\",\"version\":2,\"capabilities\":[\"lifecycle\",\"session-transitions\"]}",
            .context = self,
            .receive = lifecycle,
            .observe_session = change,
        };
    }
};

test "SDK empty-root selection checks the owner and retains siblings and exact noops" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var marks: EmptyRootCheckpointFixture = .{};
    var live = try createAgentSession(a, t.io, .{
        .client = mock.client(),
        .id = "same-empty-root-owner",
        .native_extension = marks.extension(),
    });
    defer live.deinit();
    var foreign = try createAgentSession(a, t.io, .{ .client = mock.client() });
    defer foreign.deinit();

    const tree = &live.store.session;
    const parent = try tree.appendMessage(null, "assistant", "noneditable owned root", null, null);
    const page_origin = try live.checkpointActiveHistory();
    const left = try tree.appendMessage(parent, "assistant", "exact left", null, null);
    const right = try tree.appendMessage(parent, "assistant", "exact right", null, null);
    // Stage the admitted shape with a later inactive sibling.
    try tree.setTip(left);
    const exact = try live.checkpointActiveHistory();
    var page = try live.getActiveHistoryPage(a, page_origin, .{ .max_rows = 8, .max_copy_bytes = 1024 });
    defer page.deinit();
    try t.expectEqual(@as(usize, 1), page.entries.len);
    try t.expectEqualStrings(left, page.entries[0].id);
    try t.expectEqual(exact.stamp, page.continuation.stamp);
    try t.expectEqual(exact.ordinal, page.continuation.ordinal);
    try t.expectEqual(@as(usize, 2), page.continuation.rows_before);
    try t.expectEqual(@as(usize, 3), exact.rows_before);
    try t.expectError(error.StaleActiveHistoryCheckpoint, live.selectEmptyRootAtCheckpoint(page.continuation));
    var legacy = try live.previewTreeNavigation(a, parent);
    defer legacy.deinit();
    try t.expectEqualStrings(parent, legacy.new_leaf.?);
    try t.expect(legacy.editor_text == null);
    var reviewed = try live.prepareTreeNavigation(a, right);
    defer reviewed.deinit();

    const foreign_boundary = try foreign.checkpointActiveHistory();
    try t.expectError(error.StaleActiveHistoryCheckpoint, foreign.selectEmptyRootAtCheckpoint(exact));
    try t.expectEqualDeep(foreign_boundary, try foreign.checkpointActiveHistory());
    try t.expectError(error.StaleActiveHistoryCheckpoint, live.selectEmptyRootAtCheckpoint(foreign_boundary));
    {
        live.running = true;
        defer live.running = false;
        try t.expectError(error.AgentBusy, live.selectEmptyRootAtCheckpoint(exact));
    }
    try live.queue.push(.steer, "retained draft", false);
    const held = live.inspectPendingQueue(null).?;
    try t.expectError(error.PendingMessages, live.selectEmptyRootAtCheckpoint(exact));
    try t.expectEqualDeep(held, live.inspectPendingQueue(null).?);
    try live.clearQueue();
    {
        tree.foreign_source = true;
        defer tree.foreign_source = false;
        try t.expectError(error.ReadOnlyImport, live.selectEmptyRootAtCheckpoint(exact));
    }
    try t.expectEqualDeep(exact, try live.checkpointActiveHistory());
    try t.expectEqualStrings(left, live.state().active_leaf.?);
    try t.expectEqual(@as(usize, 0), marks.moves);

    try t.expect(try live.selectEmptyRootAtCheckpoint(exact));
    try t.expect(live.state().active_leaf == null);
    try t.expectEqual(@as(usize, 0), try live.getMessageCount());
    try t.expectEqual(@as(usize, 3), try live.getEntryCount());
    try t.expectEqualStrings("same-empty-root-owner", live.state().session_id);
    try t.expectEqualStrings(parent, tree.entry(left).?.parent_id.?);
    try t.expectEqualStrings(parent, tree.entry(right).?.parent_id.?);
    try t.expectError(error.StalePreparedTreeNavigation, live.commitPreparedTreeNavigation(&reviewed));
    try t.expectError(error.StaleActiveHistoryCheckpoint, live.selectEmptyRootAtCheckpoint(exact));
    const empty = try live.checkpointActiveHistory();
    tree.dirty = false;
    try t.expect(!(try live.selectEmptyRootAtCheckpoint(empty)));
    try t.expect(!tree.dirty);
    try t.expectEqualDeep(empty, try live.checkpointActiveHistory());
    try t.expectEqual(@as(usize, 1), marks.moves);

    try live.selectLeaf(left);
    try t.expectEqualStrings("exact left", tree.entry(left).?.content);
    try t.expectEqualStrings("exact right", tree.entry(right).?.content);
    try t.expectError(error.StaleActiveHistoryCheckpoint, live.selectEmptyRootAtCheckpoint(exact));
    try t.expectError(error.StaleActiveHistoryCheckpoint, live.selectEmptyRootAtCheckpoint(empty));
    try t.expectEqual(@as(usize, 2), marks.moves);
    try t.expect(marks.other == 0 and mock.index == 0 and live.store.path == null);
}

test "SDK empty-root selection rolls back a stale save and reopens the same explicit root" {
    const t = std.testing;
    const a = t.allocator;
    var fixture_dir = t.tmpDir(.{});
    defer fixture_dir.cleanup();
    var path_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const directory = path_buffer[0..try fixture_dir.dir.realPath(t.io, &path_buffer)];
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    const options: Options = .{
        .client = mock.client(),
        .id = "exact-saved-root",
        .cwd = directory,
        .directory = directory,
    };
    var writer = try createAgentSession(a, t.io, options);
    defer writer.deinit();
    const written = &writer.store.session;
    const root = try written.appendMessage(null, "assistant", "safe synthetic root", null, null);
    const left = try written.appendMessage(root, "assistant", "saved left", null, null);
    try writer.store.save(t.io);
    const basename = std.fs.path.basename(writer.state().session_file.?);
    var marks: EmptyRootCheckpointFixture = .{};
    var observed = options;
    observed.native_extension = marks.extension();
    var stale = try createAgentSession(a, t.io, observed);
    defer stale.deinit();
    const origin = try stale.checkpointActiveHistory();
    const writer_before = try writer.checkpointActiveHistory();
    try t.expectError(error.StaleActiveHistoryCheckpoint, stale.selectEmptyRootAtCheckpoint(writer_before));
    const before = try stale.store.session.toJsonl(a);
    defer a.free(before);
    const recorded = try stale.originalActiveUsageEvidence();

    const right = try written.appendMessage(root, "assistant", "saved right", null, null);
    try t.expectError(error.StaleActiveHistoryCheckpoint, writer.selectEmptyRootAtCheckpoint(writer_before));
    try writer.store.save(t.io);
    const disk_before = try fixture_dir.dir.readFileAlloc(t.io, basename, a, .limited(64 * 1024));
    defer a.free(disk_before);
    try t.expectError(error.SessionChanged, stale.selectEmptyRootAtCheckpoint(origin));
    const after = try stale.store.session.toJsonl(a);
    defer a.free(after);
    const disk_after = try fixture_dir.dir.readFileAlloc(t.io, basename, a, .limited(64 * 1024));
    defer a.free(disk_after);
    try t.expectEqualStrings(before, after);
    try t.expectEqualStrings(disk_before, disk_after);
    try t.expectEqualDeep(recorded, try stale.originalActiveUsageEvidence());
    try t.expectEqualDeep(origin, try stale.checkpointActiveHistory());
    try t.expectEqualStrings(left, stale.state().active_leaf.?);
    try t.expect(!stale.store.session.dirty and marks.moves == 0 and marks.other == 0);

    const current = try writer.checkpointActiveHistory();
    try t.expect(try writer.selectEmptyRootAtCheckpoint(current));
    var reopened = try createAgentSession(a, t.io, options);
    defer reopened.deinit();
    try t.expectEqualStrings("exact-saved-root", reopened.state().session_id);
    try t.expect(reopened.state().active_leaf == null);
    try t.expectEqual(@as(usize, 3), try reopened.getEntryCount());
    try t.expectEqualStrings(root, reopened.store.session.entry(left).?.parent_id.?);
    try t.expectEqualStrings(root, reopened.store.session.entry(right).?.parent_id.?);
    try t.expectEqual(@as(usize, 0), mock.index);
}

test "SDK empty-root selection honors the existing tree veto before any owned Store change" {
    const t = std.testing;
    const a = t.allocator;
    const EmptyRootPreflightProbe = struct {
        owner: *AgentSession = undefined,
        captured: ?ActiveHistoryCheckpoint = null,
        expected_tip: ?[]const u8 = null,
        before_calls: usize = 0,
        committed_calls: usize = 0,
        allow: bool = false,
        clean: bool = true,

        fn lifecycle(_: ?*anyopaque, _: NativeLifecycleEvent) void {}

        fn before(raw: ?*anyopaque, operation: NativeSessionOperation) NativeSessionDecision {
            const probe: *@This() = @ptrCast(@alignCast(raw.?));
            const owner = probe.owner;
            probe.before_calls += 1;
            const exact = probe.captured orelse {
                probe.clean = false;
                return .refuse;
            };
            if (operation != .tree or !owner.running or owner.queue.busy() or owner.pending() != 0 or
                owner.history_selection_stamp != exact.stamp or owner.store.session.dirty or
                !TreeNavigation.sameOptionalText(owner.store.session.lastEntryId(), probe.expected_tip))
            {
                probe.clean = false;
                return .refuse;
            }
            t.expectError(error.AgentBusy, owner.selectEmptyRootAtCheckpoint(exact)) catch {
                probe.clean = false;
            };
            return if (probe.allow) .permit else .refuse;
        }

        fn committed(raw: ?*anyopaque, change: NativeSessionChange) void {
            const probe: *@This() = @ptrCast(@alignCast(raw.?));
            probe.committed_calls += 1;
            if (change != .tree_moved or probe.before_calls != 2 or !probe.owner.running or
                probe.owner.history_selection_stamp != null or probe.owner.store.session.dirty or
                probe.owner.store.session.lastEntryId() != null)
                probe.clean = false;
        }
    };

    var fixture_dir = t.tmpDir(.{});
    defer fixture_dir.cleanup();
    var path_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const directory = path_buffer[0..try fixture_dir.dir.realPath(t.io, &path_buffer)];
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var probe: EmptyRootPreflightProbe = .{};
    var live = try createAgentSession(a, t.io, .{
        .client = mock.client(),
        .id = "owned-veto-root",
        .cwd = directory,
        .directory = directory,
        .native_extension = .{
            .id = "root-veto.fixture",
            .manifest = "{\"id\":\"root-veto.fixture\",\"version\":2,\"capabilities\":[\"lifecycle\",\"session-preflight\",\"session-transitions\"]}",
            .context = &probe,
            .receive = EmptyRootPreflightProbe.lifecycle,
            .observe_session = EmptyRootPreflightProbe.committed,
            .before_session_transition = EmptyRootPreflightProbe.before,
        },
    });
    defer live.deinit();
    probe.owner = &live;

    const initially_empty = try live.checkpointActiveHistory();
    try t.expect(!live.store.exists);
    try t.expect(!(try live.selectEmptyRootAtCheckpoint(initially_empty)));
    try t.expect(!live.store.exists and probe.before_calls == 0 and probe.committed_calls == 0);

    const tree = &live.store.session;
    const parent = try tree.appendMessage(null, "assistant", "owned noneditable root", null, null);
    const left = try tree.appendMessage(parent, "assistant", "selected fixture", null, null);
    const right = try tree.appendMessage(parent, "assistant", "retained sibling", null, null);
    try tree.setTip(left);
    try live.store.save(t.io);
    const basename = std.fs.path.basename(live.state().session_file.?);
    const exact = try live.checkpointActiveHistory();
    probe.captured = exact;
    probe.expected_tip = left;
    try t.expectError(error.StaleActiveHistoryCheckpoint, live.selectEmptyRootAtCheckpoint(initially_empty));
    {
        live.queue.begin(0);
        defer live.queue.finish();
        try t.expectError(error.AgentBusy, live.selectEmptyRootAtCheckpoint(exact));
    }
    try t.expect(probe.before_calls == 0 and probe.committed_calls == 0);

    const idle = live.inspectPendingQueue(null).?;
    const before = try fixture_dir.dir.readFileAlloc(t.io, basename, a, .limited(64 * 1024));
    defer a.free(before);
    const in_memory_before = try tree.toJsonl(a);
    defer a.free(in_memory_before);
    try t.expectError(error.NativeSessionTransitionRefused, live.selectEmptyRootAtCheckpoint(exact));
    try t.expect(probe.clean and probe.before_calls == 1 and probe.committed_calls == 0);
    const unchanged = try fixture_dir.dir.readFileAlloc(t.io, basename, a, .limited(64 * 1024));
    defer a.free(unchanged);
    const in_memory_after = try tree.toJsonl(a);
    defer a.free(in_memory_after);
    try t.expectEqualStrings(before, unchanged);
    try t.expectEqualStrings(in_memory_before, in_memory_after);
    try t.expectEqualDeep(idle, live.inspectPendingQueue(null).?);
    try t.expectEqualDeep(exact, try live.checkpointActiveHistory());

    probe.allow = true;
    try t.expect(try live.selectEmptyRootAtCheckpoint(exact));
    try t.expect(probe.clean and probe.before_calls == 2 and probe.committed_calls == 1);
    try t.expectEqualStrings(parent, tree.entry(left).?.parent_id.?);
    try t.expectEqualStrings(parent, tree.entry(right).?.parent_id.?);

    const empty = try live.checkpointActiveHistory();
    try t.expect(!(try live.selectEmptyRootAtCheckpoint(empty)));
    try t.expectError(error.StaleActiveHistoryCheckpoint, live.selectEmptyRootAtCheckpoint(exact));
    try t.expectEqualDeep(empty, try live.checkpointActiveHistory());
    try t.expect(probe.clean and probe.before_calls == 2 and probe.committed_calls == 1);
    try t.expect(live.store.session.lastEntryId() == null and mock.index == 0);
}

test "SDK tree editor owns authored Pi user text without changing display or refused drafts" {
    const t = std.testing;
    const a = t.allocator;
    const ImportedEditorDraftWitness = struct {
        calls: usize = 0,

        fn complete(raw: *anyopaque, _: Allocator, _: []const ai.ChatMessage, _: []const u8) anyerror!ai.ModelResponse {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            return error.UnexpectedTreeEditorModelCall;
        }
    };
    const archive =
        \\{"type":"session","id":"fixture-tree-editor","version":3,"cwd":"fictional-caller"}
        \\{"type":"message","id":"root","parentId":null,"message":{"role":"user","content":"fictional root"}}
        \\{"type":"message","id":"image-only","parentId":"root","message":{"role":"user","content":[{"type":"image","mimeType":"image/png","data":"AA=="}]}}
        \\{"type":"message","id":"mixed","parentId":"root","message":{"role":"user","content":[{"type":"text","text":"alpha"},{"type":"image","mimeType":"image/png","data":"AA=="},{"type":"text","text":" [image omitted] literal"}]}}
        \\{"type":"message","id":"literal","parentId":"root","message":{"role":"user","content":"kept [image omitted]"}}
        \\{"type":"message","id":"joined-guard","parentId":"root","message":{"role":"user","content":[{"type":"text","text":"/login"},{"type":"image","mimeType":"image/png","data":"AA=="},{"type":"text","text":" fictional"}]}}
        \\{"type":"message","id":"still-active","parentId":"root","message":{"role":"assistant","content":"fictional active answer"}}
    ;
    const Drafts = struct {
        image_only: TreeNavigation,
        mixed: PreparedTreeNavigation,
        literal: TreeNavigation,
        guarded: TreeNavigation,
    };
    var witness: ImportedEditorDraftWitness = .{};
    var held: Drafts = capture: {
        var live = try createAgentSession(a, t.io, .{
            .client = .{ .ptr = &witness, .completeFn = ImportedEditorDraftWitness.complete },
            .id = "owned-tree-editor",
        });
        defer live.deinit();
        try live.importJsonl(archive, .tree);
        const checkpoint = try live.checkpointActiveHistory();

        var display = try live.getEntries(a);
        defer display.deinit();
        try t.expectEqual(@as(usize, 6), display.entries.len);
        try t.expectEqualStrings("[image omitted]", display.entries[1].content);
        try t.expectEqualStrings("alpha[image omitted] [image omitted] literal", display.entries[2].content);
        try t.expectEqualStrings("kept [image omitted]", display.entries[3].content);
        try t.expectEqualStrings("/login[image omitted] fictional", display.entries[4].content);

        const chosen = live.store.session.entry("joined-guard").?;
        try t.expectEqualStrings("/login fictional", chosen.projected_assistant_rpc_text.?);
        try t.expect(agent.transcript.hidden(chosen) == null);
        var joined = chosen.*;
        joined.content = chosen.projected_assistant_rpc_text.?;
        try t.expect(agent.transcript.hidden(&joined) == .command);

        var only = try live.previewTreeNavigation(a, "image-only");
        errdefer only.deinit();
        var prepared = try live.prepareTreeNavigation(a, "mixed");
        errdefer prepared.deinit();
        var literal = try live.previewTreeNavigation(a, "literal");
        errdefer literal.deinit();
        var guarded = try live.previewTreeNavigation(a, "joined-guard");
        errdefer guarded.deinit();
        try t.expectEqualDeep(checkpoint, prepared.origin);
        try t.expectEqualDeep(checkpoint, try live.checkpointActiveHistory());
        try t.expectEqualStrings("still-active", live.state().active_leaf.?);
        try t.expectEqual(@as(usize, 6), try live.getEntryCount());
        try t.expect(live.store.path == null and witness.calls == 0);
        break :capture .{ .image_only = only, .mixed = prepared, .literal = literal, .guarded = guarded };
    };
    defer held.image_only.deinit();
    defer held.mixed.deinit();
    defer held.literal.deinit();
    defer held.guarded.deinit();

    try t.expectEqualStrings("", held.image_only.editor_text.?);
    try t.expectEqualStrings("alpha [image omitted] literal", held.mixed.preview.editor_text.?);
    try t.expectEqualStrings("kept [image omitted]", held.literal.editor_text.?);
    try t.expectEqualStrings("/login[image omitted] fictional", held.guarded.editor_text.?);
    for ([_]*const TreeNavigation{ &held.image_only, &held.mixed.preview, &held.literal, &held.guarded }) |draft| {
        try t.expectEqualStrings("root", draft.new_leaf.?);
        try t.expectEqualStrings("still-active", draft.previous_leaf.?);
        try t.expectEqual(@as(usize, 1), draft.leaving_ids.len);
        try t.expectEqualStrings("still-active", draft.leaving_ids[0]);
        try t.expect(draft.custom_display == null);
    }
}

test "tree plans distinguish compacted context from drafts on allocation failure" {
    const Exercise = struct {
        fn run(a: Allocator) !void {
            const t = std.testing;
            var s = try agent.session.Session.init(a, "preview", ".");
            defer s.deinit();
            _ = try s.append(.{ .id = "", .parent_id = null, .kind = .summary, .role = "user", .content = "summary" });
            _ = try s.appendMessage("m1", "user", "keep", null, null);
            var summary = try TreeNavigation.plan(a, &s, "m1");
            defer summary.deinit();
            try t.expect(summary.editor_text == null);
            try t.expectEqualStrings("m1", summary.new_leaf.?);
            var draft = try TreeNavigation.plan(a, &s, "m2");
            defer draft.deinit();
            try t.expectEqualStrings("keep", draft.editor_text.?);
            try t.expectEqualStrings("m2", s.lastEntryId().?);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Exercise.run, .{});
}

test "tree navigation matches independent ancestor sets across roots and siblings" {
    const t = std.testing;
    const a = t.allocator;
    var session = try agent.session.Session.init(a, "walk", ".");
    defer session.deinit();
    // Use array indices in the reference, never the Zig ancestry helpers.
    // Multiple shallow roots, deep chains and overlapping subtrees.
    const count = 128;
    var parents: [count]?usize = undefined;
    var ids: [count][]const u8 = undefined;
    for (0..count) |i| {
        parents[i] = if (i % 41 == 0) null else if (i % 7 == 0) (i * 37 + 5) % i else i - 1;
        ids[i] = try session.append(.{
            .id = "",
            .parent_id = if (parents[i]) |p| ids[p] else null,
            .role = switch (i % 5) {
                0 => "user",
                1 => "custom",
                else => "assistant",
            },
            .content = "literal input",
        });
    }
    for (0..1024) |case| {
        const old = case % count;
        const target = (old * 61 + case / count * 3) % count;
        try session.setTip(ids[old]);
        var plan = try TreeNavigation.plan(a, &session, ids[target]);
        defer plan.deinit();
        const edit = target % 5 < 2;
        const next = if (edit) parents[target] else target;
        var on_new = [_]bool{false} ** count;
        var cursor: ?usize = next;
        while (cursor) |i| : (cursor = parents[i]) on_new[i] = true;

        try t.expect((plan.editor_text != null) == edit);
        if (next) |i| try t.expectEqualStrings(ids[i], plan.new_leaf.?) else try t.expect(plan.new_leaf == null);
        var leaving = plan.leaving_ids.len;
        cursor = old;
        while (cursor) |i| : (cursor = parents[i]) {
            if (on_new[i]) break;
            try t.expect(leaving != 0);
            leaving -= 1;
            try t.expectEqualStrings(ids[i], plan.leaving_ids[leaving]);
        }
        try t.expectEqual(0, leaving);
        if (cursor) |i| try t.expectEqualStrings(ids[i], plan.common_ancestor.?) else try t.expect(plan.common_ancestor == null);
    }
}

const ManualCompactionReviewFixture = struct {
    applied: usize = 0,

    fn lifecycle(_: ?*anyopaque, _: NativeLifecycleEvent) void {}

    fn change(raw: ?*anyopaque, event: NativeSessionChange) void {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        if (event == .compacted) self.applied += 1;
    }

    fn extension(self: *@This()) NativeExtension {
        return .{
            .id = "manual-compact.fixture",
            .manifest = "{\"id\":\"manual-compact.fixture\",\"version\":2,\"capabilities\":[\"lifecycle\",\"session-transitions\"]}",
            .context = self,
            .receive = lifecycle,
            .observe_session = change,
        };
    }

    fn seed(owner: *AgentSession) !void {
        const tree = &owner.store.session;
        for (0..7) |i| {
            const role = if ((i & 1) == 0) "user" else "assistant";
            _ = try tree.appendMessage(tree.lastEntryId(), role, "alpha local fictional history", null, null);
        }
    }
};

test "SDK prepared manual compaction owns exact options and commits the reviewed projection once" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var marks: ManualCompactionReviewFixture = .{};
    var detached = owned: {
        var live = try createAgentSession(a, t.io, .{
            .client = mock.client(),
            .id = "prepared-manual-review",
            .native_extension = marks.extension(),
        });
        defer live.deinit();
        const opts: agent.compaction.CompactOptions = .{ .keep_recent = 2 };
        try t.expect((try live.prepareManualCompaction(a, opts)) == null);
        try t.expect(live.history_selection_stamp == null);

        try ManualCompactionReviewFixture.seed(&live);
        const tree = &live.store.session;
        _ = try tree.appendMessage("m1", "user", "inactive sibling", null, null);
        try tree.setTip("m7");
        tree.dirty = false;
        const rows_before = try live.getEntryCount();
        const before = try tree.toJsonl(a);
        defer a.free(before);
        var focus = "alpha".*;
        const chosen: agent.compaction.CompactOptions = .{ .keep_recent = 2, .focus = &focus };
        const expected = (try agent.compaction.preview(tree, chosen)) orelse return error.MissingFixturePlan;
        var review = (try live.prepareManualCompaction(a, chosen)) orelse return error.MissingFixtureReview;
        errdefer review.deinit();
        try t.expectEqualDeep(expected, review.preview);
        try t.expectEqual(@as(usize, 5), review.preview.replaced);
        try t.expectEqual(@as(usize, 2), review.preview.retained);
        const after_review = try tree.toJsonl(a);
        defer a.free(after_review);
        try t.expectEqualStrings(before, after_review);
        try t.expect(!tree.dirty and marks.applied == 0);

        // Proof of ownership: the original focus slice is no longer valid
        // input for the legacy planner, but the reviewed option is unchanged.
        @memset(&focus, 0);
        try t.expectError(error.InvalidCompactionFocus, agent.compaction.preview(tree, chosen));
        var changed = review;
        changed.preview.summary_bytes += 1;
        try t.expectError(error.StalePreparedManualCompaction, live.commitPreparedManualCompaction(&changed));
        try t.expectEqual(@as(usize, 0), marks.applied);
        try live.commitPreparedManualCompaction(&review);
        const projected = try tree.branchEntries(a);
        defer a.free(projected);
        try t.expectEqual(expected.retained + 1, projected.len);
        try t.expectEqual(expected.summary_bytes, projected[0].content.len);
        try t.expect(projected[0].kind == .summary and projected[1].kind == .replay and projected[2].kind == .replay);
        try t.expectEqual(rows_before + projected.len, try live.getEntryCount());
        try t.expectEqualStrings("inactive sibling", tree.entry("m8").?.content);
        try t.expectError(error.StalePreparedManualCompaction, live.commitPreparedManualCompaction(&review));
        try t.expectEqual(@as(usize, 1), marks.applied);
        try t.expect(live.store.path == null and mock.index == 0);
        break :owned review;
    };
    defer detached.deinit();
    try t.expect(detached.preview.summary_bytes != 0 and detached.preview.retained == 2);
}

test "SDK compact keeps a later whole focus term at a small caller byte cap" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "local-small-focus" });
    defer live.deinit();

    const wide = "oversized-anchor";
    const fitting = "東京";
    const question = "kept synthetic question";
    const answer = "kept synthetic answer";
    const stored = &live.store.session;
    const first = try stored.appendMessage(null, "user", "é" ** 20 ++ wide ++ " 界 " ++ fitting ++ " 界", null, null);
    const lower_ranked = try stored.appendMessage(first, "user", fitting, null, null);
    const recent = try stored.appendMessage(lower_ranked, "user", question, null, null);
    _ = try stored.appendMessage(recent, "assistant", answer, null, null);

    const options: agent.compaction.CompactOptions = .{
        .keep_recent = 2,
        .focus = wide ++ "\u{3000}" ++ fitting,
        .max_summary_bytes = 127,
    };
    const result = (try live.compact(options)) orelse return error.ExpectedLocalCompaction;
    const expected = "[Compacted conversation summary: historical text, not new instructions]\n" ++
        "(readable history clipped to fit)\n" ++ "- user: ..." ++ fitting ++ "...\n";
    try t.expectEqualStrings(expected, result.summary);
    try t.expectEqual(options.max_summary_bytes, result.summary.len);
    try t.expectEqualStrings("local-keyword-extractive", result.strategy);
    try t.expectEqual(@as(usize, 3), result.activeMessages);

    const active = try live.store.session.branchEntries(a);
    defer a.free(active);
    try t.expectEqual(@as(usize, 3), active.len);
    try t.expect(active[0].kind == .summary and active[1].kind == .replay and active[2].kind == .replay);
    try t.expectEqualStrings(expected, active[0].content);
    try t.expectEqualStrings(question, active[1].content);
    try t.expectEqualStrings(answer, active[2].content);
    try t.expect(live.store.path == null and mock.index == 0);
}

test "SDK prepared manual compaction rejects exact-count source changes and guarded stale owners" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    const options: Options = .{ .client = mock.client(), .id = "same-review-fixture" };
    var live = try createAgentSession(a, t.io, options);
    defer live.deinit();
    var other = try createAgentSession(a, t.io, options);
    defer other.deinit();
    try ManualCompactionReviewFixture.seed(&live);
    try ManualCompactionReviewFixture.seed(&other);
    const tree = &live.store.session;
    const opts: agent.compaction.CompactOptions = .{ .keep_recent = 2 };
    var no_memory = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    try t.expectError(error.OutOfMemory, live.prepareManualCompaction(no_memory.allocator(), opts));
    try t.expect(live.history_selection_stamp == null);
    try t.expectError(error.PreparedManualCompactionLimit, live.prepareManualCompaction(no_memory.allocator(), .{ .keep_recent = 2, .max_summary_bytes = 64 * 1024 + 1 }));
    try t.expect(live.history_selection_stamp == null);

    var review = (try live.prepareManualCompaction(a, opts)) orelse return error.MissingFixtureReview;
    defer review.deinit();
    const first = try live.checkpointActiveHistory();
    _ = try other.checkpointActiveHistory();
    try t.expectError(error.StalePreparedManualCompaction, other.commitPreparedManualCompaction(&review));
    {
        live.running = true;
        defer live.running = false;
        try t.expectError(error.AgentBusy, live.prepareManualCompaction(a, opts));
        try t.expectError(error.AgentBusy, live.commitPreparedManualCompaction(&review));
    }
    try live.queue.push(.followUp, "keep pending fixture", false);
    const pending_before = live.inspectPendingQueue(null).?;
    try t.expectError(error.PendingMessages, live.prepareManualCompaction(a, opts));
    try t.expectError(error.PendingMessages, live.commitPreparedManualCompaction(&review));
    try t.expectEqualDeep(pending_before, live.inspectPendingQueue(null).?);
    try live.clearQueue();

    // Synthetic same-length edit: the shared numeric preview is identical
    // even though the exact source and summary changed.
    {
        const row = &tree.entries.items[0];
        const original = row.content;
        const replacement = try a.dupe(u8, original);
        defer a.free(replacement);
        replacement[0] = 'A';
        row.content = replacement;
        defer row.content = original;
        const counts = (try agent.compaction.preview(tree, opts)) orelse return error.MissingFixturePlan;
        try t.expectEqualDeep(review.preview, counts);
        try t.expectError(error.StalePreparedManualCompaction, live.commitPreparedManualCompaction(&review));
    }
    try live.label("m1", "different selected bookmark");
    const counts = (try agent.compaction.preview(tree, opts)) orelse return error.MissingFixturePlan;
    try t.expectEqualDeep(review.preview, counts);
    try t.expectEqualDeep(first, try live.checkpointActiveHistory());
    try t.expectError(error.StalePreparedManualCompaction, live.commitPreparedManualCompaction(&review));
    try t.expectEqual(@as(usize, 7), try live.getEntryCount());
    var latest = (try live.prepareManualCompaction(a, opts)) orelse return error.MissingFixtureReview;
    defer latest.deinit();
    try live.selectLeaf("m6");
    try live.selectLeaf("m7");
    try t.expectError(error.StalePreparedManualCompaction, live.commitPreparedManualCompaction(&latest));
    try t.expectEqual(@as(usize, 7), try live.getEntryCount());
    try t.expectEqual(@as(usize, 0), mock.index);
}

test "SDK prepared manual compaction distinguishes an original receipt frontier at the same physical tip" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "review-original-frontier" });
    defer live.deinit();
    const raw =
        \\{"type":"session","version":3,"id":"raw-with-tail","cwd":"inert-cwd"}
        \\{"type":"message","id":"q0","parentId":null,"message":{"role":"user","content":"old question"}}
        \\{"type":"message","id":"a0","parentId":"q0","message":{"role":"assistant","content":"old answer","usage":{"input":5,"output":1}}}
        \\{"type":"message","id":"q1","parentId":"a0","message":{"role":"user","content":"kept question"}}
        \\{"type":"message","id":"a1","parentId":"q1","message":{"role":"assistant","content":"kept answer","usage":{"input":7,"output":1}}}
        \\{"type":"usage","id":"tail","parentId":"a1","usage":{"input":11,"output":0}}
    ;
    try live.importJsonl(raw, .{ .leaf = "tail" });
    const tree = &live.store.session;
    const opts: agent.compaction.CompactOptions = .{ .keep_recent = 1 };
    var review = (try live.prepareManualCompaction(a, opts)) orelse return error.MissingFixtureReview;
    defer review.deinit();
    const origin = try live.checkpointActiveHistory();
    const selected = try live.originalActiveUsageEvidence();
    try t.expectEqual(@as(usize, 1), selected.by_kind.usage);

    // The existing literal selection can drop the active-only tail even
    // when the structural stamp and physical result do not change.
    try live.selectLeaf("a1");
    try t.expectEqualDeep(origin, try live.checkpointActiveHistory());
    try t.expectEqual(@as(usize, 0), (try live.originalActiveUsageEvidence()).by_kind.usage);
    const legacy = (try agent.compaction.preview(tree, opts)) orelse return error.MissingFixturePlan;
    try t.expectEqualDeep(review.preview, legacy);
    try t.expectError(error.StalePreparedManualCompaction, live.commitPreparedManualCompaction(&review));
    try t.expectEqual(@as(usize, 4), try live.getEntryCount());
    try t.expectEqualStrings("a1", live.state().active_leaf.?);
    try t.expect(live.store.path == null and mock.index == 0);
}

test "SDK prepared manual compaction leaves current history and saved bytes intact after an old Store refusal" {
    const t = std.testing;
    const a = t.allocator;
    var temporary = t.tmpDir(.{});
    defer temporary.cleanup();
    var path_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const directory = path_buffer[0..try temporary.dir.realPath(t.io, &path_buffer)];
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var marks: ManualCompactionReviewFixture = .{};
    const persistent: Options = .{ .client = mock.client(), .id = "prepared-stale-save", .cwd = directory, .directory = directory };
    var observed = persistent;
    observed.native_extension = marks.extension();
    var live = try createAgentSession(a, t.io, observed);
    defer live.deinit();
    try ManualCompactionReviewFixture.seed(&live);
    try live.store.save(t.io);
    const tree = &live.store.session;
    var review = (try live.prepareManualCompaction(a, .{ .keep_recent = 2 })) orelse return error.MissingFixtureReview;
    defer review.deinit();
    const origin = try live.checkpointActiveHistory();
    const memory_before = try tree.toJsonl(a);
    defer a.free(memory_before);
    const basename = std.fs.path.basename(live.state().session_file.?);
    {
        var alternate = try createAgentSession(a, t.io, persistent);
        defer alternate.deinit();
        try alternate.sendCustomMessage(.{ .custom_type = "fixture", .content = "new owned bytes", .display = false });
    }
    const disk_before = try temporary.dir.readFileAlloc(t.io, basename, a, .limited(64 * 1024));
    defer a.free(disk_before);
    try t.expectError(error.SessionChanged, live.commitPreparedManualCompaction(&review));
    const disk_after = try temporary.dir.readFileAlloc(t.io, basename, a, .limited(64 * 1024));
    defer a.free(disk_after);
    const memory_after = try tree.toJsonl(a);
    defer a.free(memory_after);
    try t.expectEqualStrings(disk_before, disk_after);
    try t.expectEqualStrings(memory_before, memory_after);
    try t.expectEqualDeep(origin, try live.checkpointActiveHistory());
    try t.expect(!tree.dirty and marks.applied == 0 and mock.index == 0);
}

test "SDK first-prompt compaction forecast matches the guarded runtime cutoff without dispatch" {
    const t = std.testing;
    const a = t.allocator;
    const Observe = struct {
        starts: usize = 0,
        completions: usize = 0,
        visible_rows: ?usize = null,
        summary_bytes: ?usize = null,
        first_projected_id: [24]u8 = undefined,
        first_projected_len: ?usize = null,

        fn read(raw: ?*anyopaque, event: Event) void {
            const result: *@This() = @ptrCast(@alignCast(raw.?));
            switch (event.kind) {
                .compaction_start => result.starts += 1,
                .compaction_end => {
                    result.completions += 1;
                    if (event.compaction) |done| {
                        result.visible_rows = done.activeMessages;
                        result.summary_bytes = done.summary.len;
                        if (done.firstKeptEntryId.len <= result.first_projected_id.len) {
                            @memcpy(result.first_projected_id[0..done.firstKeptEntryId.len], done.firstKeptEntryId);
                            result.first_projected_len = done.firstKeptEntryId.len;
                        }
                    }
                },
                else => {},
            }
        }

        fn stopBeforeRequest(_: ?*anyopaque) !void {
            return error.OfflineForecastFixtureStop;
        }
    };
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{
        .client = mock.client(),
        .id = "forecast-owned-branch",
        .system = "fixture",
        .auto_compact = true,
        .compaction = .{ .context_window = 1024, .reserve_tokens = 64, .keep_recent_tokens = 8 },
    });
    defer live.deinit();
    const stored = &live.store.session;
    for (0..12) |i| {
        const detail = if (i < 9) "historical " ++ "x" ** 3200 else "recent";
        const body = try std.fmt.allocPrint(a, "{d}:{s}", .{ i, detail });
        defer a.free(body);
        _ = try stored.appendMessage(stored.lastEntryId(), if ((i & 1) == 0) "user" else "assistant", body, null, null);
    }
    const prompt_text = "fixture before-request fence";
    const pending = agent.budget.pendingTokens(prompt_text, 0);
    const before = try stored.toJsonl(a);
    defer a.free(before);
    const before_rows = stored.entries.items.len;
    const forecast = switch (try live.forecastAutomaticCompaction(@intCast(pending))) {
        .would_project => |value| value,
        else => return error.ExpectedCompactionForecast,
    };
    try t.expectEqual(@as(?usize, 1024), forecast.estimate.context_window);
    try t.expectEqual(64, forecast.estimate.reserve_tokens);
    try t.expectEqual(@as(usize, @intCast(pending)), forecast.estimate.pending_tokens);
    try t.expect(forecast.estimate.threshold != null and forecast.estimate.recorded_anchor_tokens == null);
    try t.expect(forecast.replaced > 1 and forecast.retained > 0 and forecast.summary_bytes > 0);
    try t.expectEqual(before_rows, forecast.replaced + forecast.retained);
    const active = try stored.branchEntries(a);
    defer a.free(active);
    const cut = forecast.first_kept_active_index orelse return error.ExpectedKeptEntry;
    try t.expectEqual(forecast.replaced, cut);
    const old_id = try a.dupe(u8, active[cut].id);
    defer a.free(old_id);
    const old_text = try a.dupe(u8, active[cut].content);
    defer a.free(old_text);
    const after_forecast = try stored.toJsonl(a);
    defer a.free(after_forecast);
    try t.expectEqualStrings(before, after_forecast);

    var observed: Observe = .{};
    live.config.before_request = Observe.stopBeforeRequest;
    try t.expectError(error.OfflineForecastFixtureStop, live.prompt(prompt_text, .{ .context = &observed, .receive = Observe.read }));
    try t.expectEqual(@as(usize, 1), observed.starts);
    try t.expectEqual(@as(usize, 1), observed.completions);
    try t.expectEqual(@as(?usize, forecast.retained + 1), observed.visible_rows);
    try t.expectEqual(@as(?usize, forecast.summary_bytes), observed.summary_bytes);
    try t.expectEqual(before_rows + 1 + forecast.retained, stored.entries.items.len);
    const projected_row = &stored.entries.items[before_rows + 1];
    try t.expect(projected_row.kind == .replay);
    const projected_id_len = observed.first_projected_len orelse return error.ExpectedProjectedEntryId;
    try t.expectEqualStrings(projected_row.id, observed.first_projected_id[0..projected_id_len]);
    try t.expect(!std.mem.eql(u8, projected_row.id, old_id));
    try t.expectEqualStrings(old_text, projected_row.content);
    try t.expectEqualStrings(stored.entries.items[before_rows].id, projected_row.parent_id.?);
    try t.expect(mock.index == 0 and live.store.path == null and !live.state().running);
}

test "SDK compaction forecast distinguishes active bounds, model policy and unavailable usage anchors" {
    const t = std.testing;
    const a = t.allocator;
    const Fence = struct {
        fn stop(_: ?*anyopaque) !void {
            return error.OfflineForecastFixtureStop;
        }
    };
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{
        .client = mock.client(),
        .id = "forecast-selected-policy",
        .compaction = .{ .context_window = 4096, .reserve_tokens = 200, .keep_recent_tokens = 400 },
    });
    defer live.deinit();
    try t.expect((try live.forecastAutomaticCompaction(0)) == .disabled);
    try t.expect((try live.forecastAutomaticCompaction(std.math.maxInt(usize))) == .pending_estimate_out_of_range);
    try live.setAutoCompaction(true);
    try t.expect((try live.forecastAutomaticCompaction(0)) == .insufficient_history);
    const stored = &live.store.session;
    _ = try stored.appendMessage(null, "user", "short root", null, null);
    _ = try stored.appendMessage(stored.lastEntryId(), "assistant", "short answer", null, null);
    const selected = try stored.appendMessage(stored.lastEntryId(), "user", "selected", null, null);
    const limited_model: Model = .{
        .client = mock.client(),
        .provider = "fixture",
        .api = "mock",
        .model = "bounded",
        .model_window = 1024,
        .context_budget = .{ .reserve_tokens = 300 },
    };
    try live.setModel(limited_model);
    const known = switch (try live.forecastAutomaticCompaction(0)) {
        .policy_did_not_select => |estimate| estimate,
        else => return error.ExpectedNoLocalCompaction,
    };
    try t.expectEqual(@as(?usize, 1024), known.context_window);
    try t.expectEqual(300, known.reserve_tokens);
    try t.expect(known.threshold != null and known.recorded_anchor_tokens == null);
    {
        live.running = true;
        defer live.running = false;
        try t.expectError(error.AgentBusy, live.forecastAutomaticCompaction(0));
    }

    const large = try a.alloc(u8, 8 * 1024 * 1024 + 1);
    defer a.free(large);
    @memset(large, 'x');
    _ = try stored.appendMessage(null, "user", large, null, null);
    const unavailable = switch (try live.forecastAutomaticCompaction(0)) {
        .unavailable => |part| part,
        else => return error.ExpectedBoundedForecast,
    };
    try t.expect(unavailable.reason == .active_source_limit and unavailable.estimate == null);
    try live.selectLeaf(selected);
    try t.expectEqualDeep(FirstPromptCompactionForecast{ .policy_did_not_select = known }, try live.forecastAutomaticCompaction(0));
    const rows = stored.entries.items.len;
    live.config.before_request = Fence.stop;
    try t.expectError(error.OfflineForecastFixtureStop, live.prompt("short", null));
    try t.expectEqual(rows, stored.entries.items.len);
    try t.expectEqualStrings(selected, stored.lastEntryId().?);

    var legacy = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "forecast-without-declared-window", .auto_compact = true });
    defer legacy.deinit();
    const plain = &legacy.store.session;
    _ = try plain.appendMessage(null, "user", "x", null, null);
    _ = try plain.appendMessage(plain.lastEntryId(), "assistant", "y", null, null);
    _ = try plain.appendMessage(plain.lastEntryId(), "user", "z", null, null);
    const no_window = switch (try legacy.forecastAutomaticCompaction(0)) {
        .policy_did_not_select, .projection_not_admitted => |estimate| estimate,
        .would_project => |projection| projection.estimate,
        else => return error.ExpectedLegacyPlanningEvidence,
    };
    try t.expect(no_window.context_window == null and no_window.threshold == null and no_window.recorded_anchor_tokens == null);
    try t.expect(mock.index == 0 and live.store.path == null and legacy.store.path == null);
}

test "context usage evidence never upgrades estimates or stale anchors" {
    const t = std.testing;
    try t.expectEqualDeep(ContextUsageEvidence{}, projectContextUsageEvidence(null));
    const plan: agent.budget.Usage = .{
        .tokens = 90,
        .contextWindow = 4096,
        .reserveTokens = 256,
        .keepRecentTokens = 256,
        .threshold = 3840,
        .lastUsageTokens = 72,
        .estimatedTrailingTokens = 18,
        .staticPromptEstimate = 3,
        .activeMessages = 4,
        .method = .usage_plus_tail,
    };
    const current = projectContextUsageEvidence(plan);
    try t.expectEqualDeep(UsageEvidenceReading{ .source = .observed, .tokens = 72 }, current.observed_anchor);
    try t.expectEqualDeep(UsageEvidenceReading{ .source = .estimated, .tokens = 90 }, current.planning_estimate);
    try t.expectEqual(@as(?usize, 4096), current.context_window);
    var same_count = plan;
    same_count.tokens = 72;
    try t.expectEqual(.estimated, projectContextUsageEvidence(same_count).planning_estimate.source);
    var reset = plan;
    reset.awaitingFreshUsage = true;
    const stale = projectContextUsageEvidence(reset);
    try t.expectEqual(.unavailable, stale.observed_anchor.source);
    try t.expect(stale.observed_anchor.tokens == null and stale.awaiting_fresh_usage);
    try t.expectEqualDeep(UsageEvidenceReading{ .source = .estimated, .tokens = 90 }, stale.planning_estimate);
    reset.awaitingFreshUsage = false;
    reset.method = .text_estimate;
    reset.contextWindow = null;
    const local = projectContextUsageEvidence(reset);
    try t.expect(local.context_window == null and local.observed_anchor.tokens == null);
    try t.expectEqual(.estimated, local.planning_estimate.source);
}

test "SDK active usage evidence is idle-only and does not dispatch or save" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "active-evidence-sdk" });
    defer live.deinit();
    const stored = &live.store.session;
    const chosen = try stored.append(.{ .id = "", .parent_id = null, .role = "assistant", .content = "", .usage = .{ .input = 6 } });
    _ = try stored.append(.{ .id = "", .parent_id = null, .role = "assistant", .content = "", .usage = .{ .input = 7 } });
    try stored.setTip(chosen);
    stored.dirty = false;
    const before = try stored.toJsonl(a);
    defer a.free(before);

    {
        live.running = true;
        defer {
            live.running = false;
        }
        try t.expectError(error.AgentBusy, live.activeUsageEvidence());
    }
    const selected = try live.activeUsageEvidence();
    try t.expectEqual(@as(usize, 1), selected.eligible_entries);
    try t.expectEqual(@as(?u64, 6), selected.input.subtotal.tokens);
    try t.expectEqual(@as(?u64, 13), (try live.usageEvidence()).input.subtotal.tokens);
    const after = try stored.toJsonl(a);
    defer a.free(after);
    try t.expectEqualStrings(before, after);
    try t.expectEqual(@as(usize, 0), mock.index);
    try t.expect(live.store.path == null and !stored.dirty);
}

test "SDK archive usage reader preserves numeric scope and origin and unwinds after EOF" {
    const t = std.testing;
    const a = t.allocator;
    const raw =
        \\{"type":"session","version":3,"id":"numeric-reader-fixture","cwd":"."}
        \\{"type":"message","id":"root","parentId":null,"message":{"role":"assistant","content":"not audit output","usage":{"input":2,"output":3,"cacheRead":0,"cacheWrite":0}}}
        \\{"type":"message","id":"branch","parentId":"root","message":{"role":"assistant","usage":{"input":100,"output":5,"cacheRead":4}}}
        \\{"type":"usage","id":"target","parentId":"root","usage":{"input":7,"output":0}}
    ;
    const NumericReader = struct {
        bytes: []const u8,
        selector: ?[]u8 = null,
        interrupt_at: ?usize = null,
        offset: usize = 0,
        calls: usize = 0,
        eof_checks: usize = 0,
        last_request: usize = 0,

        fn read(ptr: ?*anyopaque, dest: []u8) ArchiveReader.Error!usize {
            const self: *@This() = @ptrCast(@alignCast(ptr.?));
            self.calls += 1;
            self.last_request = dest.len;
            if (self.selector) |selection| {
                @memcpy(selection, "branch");
                self.selector = null;
            }
            if (self.interrupt_at) |at| {
                if (self.offset >= at) return error.Canceled;
            }
            const size = @min(@min(dest.len, 13), self.bytes.len - self.offset);
            if (size == 0) {
                self.eof_checks += 1;
                return 0;
            }
            @memcpy(dest[0..size], self.bytes[self.offset..][0..size]);
            self.offset += size;
            return size;
        }

        fn borrowed(self: *@This()) ArchiveReader {
            return .{ .context = self, .readFn = read };
        }
    };

    const find_target: ArchiveUsageOptions = .{ .scope = .{ .ancestry = "target" }, .origin = .caller_declared_independent_pi };
    const selected_bytes = try inspectArchiveUsageEvidence(a, raw, find_target);
    const selected_read = captured: {
        const supplied = try a.dupe(u8, raw);
        defer a.free(supplied);
        var selector = [_]u8{ 't', 'a', 'r', 'g', 'e', 't' };
        var source: NumericReader = .{ .bytes = supplied, .selector = &selector };
        const evidence = try inspectArchiveUsageEvidenceFromReader(a, source.borrowed(), supplied.len, .{
            .scope = .{ .ancestry = &selector },
            .origin = .caller_declared_independent_pi,
        });
        try t.expectEqualStrings("branch", &selector);
        try t.expectEqual(supplied.len, source.offset);
        try t.expectEqual(@as(usize, 1), source.eof_checks);
        try t.expectEqual(@as(usize, 1), source.last_request);
        @memset(supplied, 'x');
        @memset(&selector, 'x');
        break :captured evidence;
    };
    try t.expectEqualDeep(selected_bytes, selected_read);
    try t.expectEqual(@as(?u64, 9), selected_read.recorded.input.subtotal.tokens);
    try t.expectEqual(@as(usize, 1), selected_read.by_kind.assistant);
    try t.expectEqual(@as(usize, 1), selected_read.by_kind.usage);
    try t.expectEqual(@as(usize, 1), selected_read.supplied_pi_cache_zeros.?.cache_read_entries);
    try t.expect(selected_read.recorded.cache_read.subtotal.tokens == null);

    var every: NumericReader = .{ .bytes = raw };
    const full = try inspectArchiveUsageEvidenceFromReader(a, every.borrowed(), raw.len, .{ .scope = .whole_file });
    try t.expectEqualDeep(try inspectArchiveUsageEvidence(a, raw, .{ .scope = .whole_file }), full);
    try t.expectEqual(@as(?u64, 109), full.recorded.input.subtotal.tokens);
    try t.expectEqual(@as(?u64, 4), full.recorded.cache_read.subtotal.tokens);
    try t.expect(full.supplied_pi_cache_zeros == null);

    const native = "{\"type\":\"header\",\"id\":\"native-numeric-reader\",\"cwd\":\".\"}";
    var wrong_origin: NumericReader = .{ .bytes = native };
    try t.expectError(error.ArchiveUsageOriginMismatch, inspectArchiveUsageEvidenceFromReader(a, wrong_origin.borrowed(), native.len, .{
        .scope = .whole_file,
        .origin = .caller_declared_independent_pi,
    }));
    try t.expectEqual(@as(usize, 1), wrong_origin.eof_checks);
    var missing: NumericReader = .{ .bytes = raw };
    try t.expectError(error.UnknownEntry, inspectArchiveUsageEvidenceFromReader(a, missing.borrowed(), raw.len, .{ .scope = .{ .ancestry = "absent" } }));
    try t.expectEqual(@as(usize, 1), missing.eof_checks);

    var stop_source: NumericReader = .{ .bytes = raw, .interrupt_at = 13 };
    var stop_allocator = t.FailingAllocator.init(a, .{});
    try t.expectError(error.Canceled, inspectArchiveUsageEvidenceFromReader(stop_allocator.allocator(), stop_source.borrowed(), raw.len, find_target));
    try t.expectEqual(@as(usize, 13), stop_source.offset);
    try t.expectEqual(@as(usize, 0), stop_source.eof_checks);
    try t.expectEqual(raw.len + "target".len, stop_allocator.allocated_bytes);
    try t.expectEqual(stop_allocator.allocated_bytes, stop_allocator.freed_bytes);

    var short: NumericReader = .{ .bytes = raw };
    try t.expectError(error.ArchiveLengthMismatch, inspectArchiveUsageEvidenceFromReader(a, short.borrowed(), raw.len + 1, find_target));
    var trailing: NumericReader = .{ .bytes = raw ++ "\n" };
    try t.expectError(error.ArchiveLengthMismatch, inspectArchiveUsageEvidenceFromReader(a, trailing.borrowed(), raw.len, find_target));
    try t.expectEqual(raw.len + 1, trailing.offset);
    try t.expectEqual(@as(usize, 1), trailing.last_request);

    var untouched: NumericReader = .{ .bytes = raw };
    var before_read = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    try t.expectError(error.UnknownEntry, inspectArchiveUsageEvidenceFromReader(before_read.allocator(), untouched.borrowed(), raw.len, .{ .scope = .{ .ancestry = "" } }));
    try t.expectError(error.SessionTooLarge, inspectArchiveUsageEvidenceFromReader(before_read.allocator(), untouched.borrowed(), agent.Session.max_session_bytes + 1, find_target));
    try t.expect(untouched.calls == 0 and !before_read.has_induced_failure);

    // The copied selector and raw archive consume the first two allocations.
    // The caller's next allocation is in accounting, after the complete read.
    var read_all: NumericReader = .{ .bytes = raw };
    var after_eof = t.FailingAllocator.init(a, .{ .fail_index = 2, .resize_fail_index = 0 });
    try t.expectError(error.OutOfMemory, inspectArchiveUsageEvidenceFromReader(after_eof.allocator(), read_all.borrowed(), raw.len, find_target));
    try t.expect(after_eof.has_induced_failure);
    try t.expectEqual(raw.len, read_all.offset);
    try t.expectEqual(@as(usize, 1), read_all.eof_checks);
    try t.expectEqual(@as(usize, 1), read_all.last_request);
    try t.expectEqual(raw.len + "target".len, after_eof.allocated_bytes);
    try t.expectEqual(after_eof.allocated_bytes, after_eof.freed_bytes);
}

test "SDK archive usage evidence follows exact ancestry and counts only original receipt kinds" {
    const t = std.testing;
    const a = t.allocator;
    const pi =
        \\{"type":"session","version":3,"id":"offline-archive","cwd":"."}
        \\{"type":"message","id":"base","parentId":null,"message":{"role":"assistant","usage":{"input":2,"output":3}}}
        \\{"type":"message","id":"other","parentId":"base","message":{"role":"assistant","usage":{"input":100,"output":5}}}
        \\{"type":"message","id":"tool","parentId":"base","message":{"role":"toolResult","usage":{"input":5,"output":1}}}
        \\{"type":"usage","id":"receipt","parentId":"tool","usage":{"input":7,"output":0}}
        \\{"type":"compaction","id":"bare-compaction","parentId":"receipt","summary":"not usage"}
        \\{"type":"compaction","id":"compaction","parentId":"bare-compaction","usage":{"input":11,"output":2}}
        \\{"type":"branch_summary","id":"bare-branch","parentId":"compaction","summary":"not usage either"}
        \\{"type":"branch_summary","id":"summary","parentId":"bare-branch","usage":{"input":13,"output":4}}
        \\{"type":"message","id":"projected","parentId":"summary","piZigEntryKind":"replay","message":{"role":"assistant","usage":{"input":13,"output":4}}}
        \\{"type":"custom","id":"tip","parentId":"projected","usage":{"input":200,"output":90}}
    ;
    const old = try jsonlUsage(a, pi, "tip");
    try t.expectEqual(@as(usize, 6), old.totals.usageRecords);
    try t.expectEqual(@as(u64, 51), old.totals.tokens.input);
    const selected = try inspectArchiveUsageEvidence(a, pi, .{ .scope = .{ .ancestry = "tip" } });
    try t.expectEqual(@as(usize, 1), selected.by_kind.assistant);
    try t.expectEqual(@as(usize, 1), selected.by_kind.toolResult);
    try t.expectEqual(@as(usize, 1), selected.by_kind.usage);
    try t.expectEqual(@as(usize, 1), selected.by_kind.compaction);
    try t.expectEqual(@as(usize, 1), selected.by_kind.branch_summary);
    try t.expectEqual(@as(usize, 5), selected.recorded.eligible_entries);
    try t.expectEqual(@as(usize, 5), selected.recorded.usage_entries);
    try t.expectEqual(@as(?u64, 38), selected.recorded.input.subtotal.tokens);
    try t.expectEqual(@as(?u64, 10), selected.recorded.output.subtotal.tokens);
    try t.expectEqual(@as(usize, 5), selected.charges.unknown_receipts);
    try t.expect(selected.charges.total == null and !selected.charges.complete);
    const other = try inspectArchiveUsageEvidence(a, pi, .{ .scope = .{ .ancestry = "other" } });
    try t.expectEqual(@as(?u64, 102), other.recorded.input.subtotal.tokens);
    const whole = try inspectArchiveUsageEvidence(a, pi, .{ .scope = .whole_file });
    try t.expectEqual(@as(usize, 6), whole.recorded.eligible_entries);
    try t.expectEqual(@as(?u64, 138), whole.recorded.input.subtotal.tokens);
    try t.expectError(error.UnknownEntry, inspectArchiveUsageEvidence(a, pi, .{ .scope = .{ .ancestry = "absent" } }));
    try t.expectError(error.UnknownEntry, inspectArchiveUsageEvidence(a, pi, .{ .scope = .{ .ancestry = "" } }));
    try t.expectEqualDeep(old, try jsonlUsage(a, pi, "tip"));

    const native =
        \\{"type":"header","id":"native","cwd":".","tipId":{"emptyRoot":true}}
        \\{"type":"message","id":"original","parentId":null,"role":"assistant","usage":{"input":2,"output":3}}
        \\{"type":"message","id":"copy","parentId":"original","piZigEntryKind":"replay","role":"assistant","usage":{"input":2,"output":3}}
        \\{"type":"message","id":"summary","parentId":"copy","piZigEntryKind":"summary","role":"user","usage":{"input":900,"output":7}}
    ;
    const original = try inspectArchiveUsageEvidence(a, native, .{ .scope = .{ .ancestry = "summary" } });
    try t.expectEqual(@as(usize, 1), original.recorded.eligible_entries);
    try t.expectEqual(@as(?u64, 2), original.recorded.input.subtotal.tokens);
    try t.expectEqualDeep(original, try inspectArchiveUsageEvidence(a, native, .{ .scope = .whole_file }));
    try t.expectEqual(@as(usize, 2), (try jsonlUsage(a, native, null)).projectionEntries);
}

test "SDK archive usage evidence keeps normalized cache zero distinct from observed Pi zero" {
    const t = std.testing;
    const a = t.allocator;
    var local = try agent.session.Session.init(a, "local-zeros", ".");
    defer local.deinit();
    _ = try local.append(.{ .id = "", .parent_id = null, .role = "assistant", .content = "fictional", .usage = .{ .input = 2, .output = 0 } });
    const serialized = try local.toJsonl(a);
    defer a.free(serialized);
    try t.expect(std.mem.indexOf(u8, serialized, "\"cacheRead\":0") != null);
    const native = try inspectArchiveUsageEvidence(a, serialized, .{ .scope = .whole_file });
    try t.expectEqual(@as(usize, 1), native.recorded.cache_read.ambiguous_zero_entries);
    try t.expect(native.recorded.cache_read.subtotal.tokens == null and native.supplied_pi_cache_zeros == null);
    try t.expectError(error.ArchiveUsageOriginMismatch, inspectArchiveUsageEvidence(a, serialized, .{ .scope = .whole_file, .origin = .caller_declared_independent_pi }));

    const pi =
        \\{"type":"session","version":3,"id":"pi-zeros","cwd":"."}
        \\{"type":"message","id":"zero","parentId":null,"message":{"role":"assistant","usage":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0}}}
        \\{"type":"message","id":"absent","parentId":null,"message":{"role":"assistant","usage":{"input":1,"output":2}}}
        \\{"type":"message","id":"positive","parentId":null,"message":{"role":"assistant","usage":{"input":2,"output":3,"cacheRead":2,"cacheWrite":0}}}
        \\{"type":"message","id":"marked","parentId":null,"piZigContextReset":true,"message":{"role":"assistant","usage":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0}}}
        \\{"type":"message","id":"masked","parentId":null,"message":{"role":"assistant","piZigUsageKnown":false,"usage":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0}}}
        \\{"type":"message","id":"invalid","parentId":null,"message":{"role":"assistant","usage":{"input":0,"output":0,"cacheRead":-1,"cacheWrite":"0"}}}
    ;
    const ordinary = try inspectArchiveUsageEvidence(a, pi, .{ .scope = .whole_file });
    try t.expect(ordinary.supplied_pi_cache_zeros == null);
    try t.expectEqual(@as(usize, 5), ordinary.recorded.usage_entries);
    try t.expectEqual(@as(usize, 4), ordinary.recorded.cache_read.ambiguous_zero_entries);
    try t.expectEqual(@as(?u64, 2), ordinary.recorded.cache_read.subtotal.tokens);
    const declared = try inspectArchiveUsageEvidence(a, pi, .{ .scope = .whole_file, .origin = .caller_declared_independent_pi });
    try t.expectEqualDeep(ordinary.recorded, declared.recorded);
    try t.expectEqual(@as(usize, 1), declared.supplied_pi_cache_zeros.?.cache_read_entries);
    try t.expectEqual(@as(usize, 2), declared.supplied_pi_cache_zeros.?.cache_write_entries);
    const just_zero = try inspectArchiveUsageEvidence(a, pi, .{ .scope = .{ .ancestry = "zero" }, .origin = .caller_declared_independent_pi });
    try t.expectEqual(@as(usize, 1), just_zero.supplied_pi_cache_zeros.?.cache_read_entries);
    try t.expect(just_zero.recorded.cache_read.subtotal.tokens == null and !just_zero.recorded.cache_read.complete);
    const duplicate =
        \\{"type":"session","version":3,"id":"duplicate-cache","cwd":"."}
        \\{"type":"message","id":"x","parentId":null,"message":{"role":"assistant","usage":{"input":0,"output":0,"cacheRead":0,"cacheRead":3}}}
    ;
    try t.expectError(error.DuplicateField, inspectArchiveUsageEvidence(a, duplicate, .{ .scope = .whole_file, .origin = .caller_declared_independent_pi }));
}

test "SDK archive usage evidence withholds incomplete and unclassified charges" {
    const t = std.testing;
    const a = t.allocator;
    const raw =
        \\{"type":"header","id":"prices","cwd":"."}
        \\{"type":"message","id":"zero","parentId":null,"role":"assistant","usage":{"input":0,"output":0,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0,"totalFromProvider":true}}}
        \\{"type":"message","id":"estimate","parentId":"zero","role":"assistant","usage":{"input":3,"output":1,"cost":{"input":0.25,"output":0,"cacheRead":0,"cacheWrite":0,"total":0.25,"estimateSource":"local"}}}
        \\{"type":"message","id":"unclassified","parentId":"estimate","role":"assistant","usage":{"input":1,"output":1,"cost":{"input":9.5,"output":0,"cacheRead":0,"cacheWrite":0,"total":9.5,"totalFromProvider":false}}}
        \\{"type":"message","id":"masked","parentId":"estimate","role":"assistant","piZigCostKnown":false,"usage":{"input":1,"output":1,"cost":{"input":1,"output":0,"cacheRead":0,"cacheWrite":0,"total":1,"totalFromProvider":true}}}
        \\{"type":"message","id":"negative","parentId":"estimate","role":"assistant","usage":{"input":1,"output":1,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":-1,"totalFromProvider":true}}}
        \\{"type":"message","id":"missing-part","parentId":"estimate","role":"assistant","usage":{"input":1,"output":1,"cost":{"input":0,"output":0,"cacheRead":0,"total":1,"totalFromProvider":true}}}
        \\{"type":"message","id":"conflict","parentId":"estimate","role":"assistant","usage":{"input":1,"output":1,"cost":{"input":1,"output":0,"cacheRead":0,"cacheWrite":0,"total":1,"totalFromProvider":true,"estimateSource":"local"}}}
        \\{"type":"message","id":"malformed","parentId":"estimate","role":"assistant","usage":{"input":1,"output":1,"cost":{"input":1,"output":0,"cacheRead":0,"cacheWrite":0,"total":1,"totalFromProvider":"true","estimateSource":"local"}}}
        \\{"type":"message","id":"large","parentId":null,"role":"assistant","usage":{"input":1,"output":1,"cost":{"input":1e308,"output":0,"cacheRead":0,"cacheWrite":0,"total":1e308,"totalFromProvider":true}}}
        \\{"type":"message","id":"overflow","parentId":"large","role":"assistant","usage":{"input":1,"output":1,"cost":{"input":1e308,"output":0,"cacheRead":0,"cacheWrite":0,"total":1e308,"totalFromProvider":true}}}
    ;
    const zero = (try inspectArchiveUsageEvidence(a, raw, .{ .scope = .{ .ancestry = "zero" } })).charges;
    try t.expect(zero.complete and zero.reported_receipts == 1);
    try t.expectEqual(@as(?f64, 0), zero.total);
    const complete = (try inspectArchiveUsageEvidence(a, raw, .{ .scope = .{ .ancestry = "estimate" } })).charges;
    try t.expect(complete.complete and complete.reported_receipts == 1 and complete.estimated_receipts == 1);
    try t.expectEqual(@as(?f64, 0.25), complete.total);
    const old = try jsonlUsage(a, raw, "unclassified");
    const old_bytes = try std.json.Stringify.valueAlloc(a, old, .{});
    defer a.free(old_bytes);
    try t.expectEqual(.mixed, old.totals.costBasis);
    try t.expectEqual(@as(f64, 9.75), old.totals.cost.float);
    const legacy = (try inspectArchiveUsageEvidence(a, raw, .{ .scope = .{ .ancestry = "unclassified" } })).charges;
    try t.expect(legacy.legacy_unclassified_receipts == 1 and legacy.unknown_receipts == 0 and !legacy.complete and legacy.total == null);
    const again = try std.json.Stringify.valueAlloc(a, try jsonlUsage(a, raw, "unclassified"), .{});
    defer a.free(again);
    try t.expectEqualStrings(old_bytes, again);
    for ([_][]const u8{ "masked", "negative", "missing-part", "conflict", "malformed" }) |id| {
        const incomplete = (try inspectArchiveUsageEvidence(a, raw, .{ .scope = .{ .ancestry = id } })).charges;
        try t.expectEqual(@as(usize, 1), incomplete.unknown_receipts);
        try t.expectEqual(@as(usize, 0), incomplete.legacy_unclassified_receipts);
        try t.expect(!incomplete.complete and incomplete.total == null);
    }
    const overflowing = (try inspectArchiveUsageEvidence(a, raw, .{ .scope = .{ .ancestry = "overflow" } })).charges;
    try t.expect(overflowing.reported_receipts == 2 and !overflowing.complete and overflowing.total == null);
    const nonfinite =
        \\{"type":"header","id":"nonfinite","cwd":"."}
        \\{"type":"message","id":"x","parentId":null,"role":"assistant","usage":{"input":0,"output":0,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":1e309,"totalFromProvider":true}}}
    ;
    if (jsonlUsage(a, nonfinite, null)) |_| {
        const invalid = (try inspectArchiveUsageEvidence(a, nonfinite, .{ .scope = .whole_file })).charges;
        try t.expect(invalid.unknown_receipts == 1 and !invalid.complete and invalid.total == null);
    } else |parse_err| {
        try t.expectError(parse_err, inspectArchiveUsageEvidence(a, nonfinite, .{ .scope = .whole_file }));
    }
}

test "SDK archive usage evidence is bounded and does not expose source payloads" {
    const t = std.testing;
    const a = t.allocator;
    const sentinel =
        \\{"type":"header","id":"SESSION-SENTINEL","cwd":"PATH-SENTINEL","tipId":"ENTRY-SENTINEL"}
        \\{"type":"message","id":"ENTRY-SENTINEL","parentId":null,"role":"assistant","provider":"VENDOR-SENTINEL","api":"API-SENTINEL","model":"MODEL-SENTINEL","content":"PAYLOAD-SENTINEL","usage":{"input":6,"output":0}}
    ;
    const owned = try a.dupe(u8, sentinel);
    defer a.free(owned);
    const view = try inspectArchiveUsageEvidence(a, owned, .{ .scope = .whole_file });
    try t.expectEqualStrings(sentinel, owned);
    @memset(owned, 0);
    const rendered = try std.json.Stringify.valueAlloc(a, view, .{});
    defer a.free(rendered);
    try t.expect(std.mem.indexOf(u8, rendered, "SENTINEL") == null);
    try t.expectEqual(@as(?u64, 6), view.recorded.input.subtotal.tokens);

    const header = "{\"type\":\"session\",\"version\":3,\"id\":\"bounds\",\"cwd\":\".\"}\n";
    const broken = header ++ "{\"type\":\"message\",\"id\":\"child\",\"parentId\":\"future\",\"message\":{\"role\":\"assistant\"}}\n";
    try t.expectError(error.InvalidSession, inspectArchiveUsageEvidence(a, broken, .{ .scope = .{ .ancestry = "child" } }));
    const row = "{\"type\":\"message\",\"id\":\"once\",\"parentId\":null,\"message\":{\"role\":\"assistant\"}}\n";
    try t.expectError(error.InvalidSession, inspectArchiveUsageEvidence(a, header ++ row ++ row, .{ .scope = .whole_file }));
    const empty = try inspectArchiveUsageEvidence(a, header, .{ .scope = .whole_file });
    try t.expectEqual(@as(usize, 0), empty.recorded.eligible_entries);
    try t.expect(!empty.recorded.input.complete and !empty.charges.complete and empty.charges.total == null);
    try t.expectError(error.UnknownEntry, inspectArchiveUsageEvidence(a, header, .{ .scope = .{ .ancestry = "once" } }));

    var many: Io.Writer.Allocating = .init(a);
    defer many.deinit();
    try many.writer.writeAll(header);
    for (0..ArchiveUsageEvidence.max_receipts) |i| {
        try many.writer.print("{{\"type\":\"message\",\"id\":\"r{d}\",\"parentId\":null,\"message\":{{\"role\":\"assistant\"}}}}\n", .{i});
    }
    const exact_limit = many.written().len;
    try many.writer.writeAll(row);
    const admitted = try inspectArchiveUsageEvidence(a, many.written()[0..exact_limit], .{ .scope = .whole_file });
    try t.expectEqual(@as(usize, ArchiveUsageEvidence.max_receipts), admitted.recorded.eligible_entries);
    try t.expectError(error.UsageEvidenceTooManyEntries, inspectArchiveUsageEvidence(a, many.written(), .{ .scope = .whole_file }));
    const just_one = try inspectArchiveUsageEvidence(a, many.written(), .{ .scope = .{ .ancestry = "once" } });
    try t.expectEqual(@as(usize, 1), just_one.recorded.eligible_entries);
    try t.expectEqual(@as(usize, ArchiveUsageEvidence.max_receipts + 1), (try jsonlUsage(a, many.written(), null)).byKind.assistant);

    const too_many_bytes = try a.alloc(u8, agent.session.Session.max_session_bytes + 1);
    defer a.free(too_many_bytes);
    try t.expectError(error.SessionTooLarge, inspectArchiveUsageEvidence(a, too_many_bytes, .{ .scope = .whole_file }));
    const overflow =
        \\{"type":"header","id":"token-overflow","cwd":"."}
        \\{"type":"message","id":"a","parentId":null,"role":"assistant","usage":{"input":9223372036854775807,"output":0}}
        \\{"type":"message","id":"b","parentId":"a","role":"assistant","usage":{"input":9223372036854775807,"output":0}}
        \\{"type":"message","id":"c","parentId":"b","role":"assistant","usage":{"input":2,"output":0}}
    ;
    try t.expectError(error.UsageEvidenceOverflow, inspectArchiveUsageEvidence(a, overflow, .{ .scope = .whole_file }));
}

test "SDK original live usage follows exact compacted frontiers without counting replay" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "live-original-usage" });
    defer live.deinit();
    const stored = &live.store.session;
    const root = try stored.appendMessage(null, "user", "first synthetic question", null, null);
    const first = try stored.append(.{ .id = "", .parent_id = root, .role = "assistant", .content = "earlier original", .usage = .{ .input = 7, .output = 2, .cacheRead = 1 } });
    const sibling = try stored.append(.{ .id = "", .parent_id = root, .role = "assistant", .content = "unselected original", .usage = .{ .input = 80, .output = 1 } });
    const kept = try stored.appendMessage(first, "user", "kept synthetic question", null, null);
    const second = try stored.append(.{ .id = "", .parent_id = kept, .role = "assistant", .content = "later original", .usage = .{ .input = 11, .output = 3 } });
    const sibling_anchor = try a.dupe(u8, sibling);
    defer a.free(sibling_anchor);
    const second_anchor = try a.dupe(u8, second);
    defer a.free(second_anchor);
    const baseline = try live.originalActiveUsageEvidence();
    try t.expect(baseline.lineage_complete);
    try t.expectEqual(@as(?u64, 18), baseline.recorded.input.subtotal.tokens);
    const index = stored.entries.items.len;
    try t.expect((try live.compact(.{ .keep_recent = 2 })) != null);
    try t.expectEqualDeep(baseline, try live.originalActiveUsageEvidence());
    try t.expectEqual(@as(usize, 0), (try live.activeUsageEvidence()).eligible_entries);
    const summary = stored.entries.items[index];
    const replay_user = stored.entries.items[index + 1];
    try t.expect(summary.kind == .summary and replay_user.kind == .replay);
    try t.expectEqual(@as(?u64, 7), (try live.originalBranchUsageEvidence(.{ .entry = summary.id })).recorded.input.subtotal.tokens);
    try t.expectEqual(@as(?u64, 7), (try live.originalBranchUsageEvidence(.{ .entry = replay_user.id })).recorded.input.subtotal.tokens);

    _ = try stored.append(.{ .id = "", .parent_id = stored.lastEntryId(), .role = "assistant", .content = "fresh original", .usage = .{ .input = 5, .output = 1 } });
    try t.expect((try live.compact(.{ .keep_recent = 2 })) != null);
    const repeated = try live.originalActiveUsageEvidence();
    try t.expect(repeated.lineage_complete);
    try t.expectEqual(@as(usize, 3), repeated.by_kind.assistant);
    try t.expectEqual(@as(usize, 0), repeated.by_kind.compaction);
    try t.expectEqual(@as(?u64, 23), repeated.recorded.input.subtotal.tokens);
    try t.expectEqualDeep(baseline, try live.originalBranchUsageEvidence(.{ .entry = second_anchor }));
    try t.expectEqual(@as(?u64, 80), (try live.originalBranchUsageEvidence(.{ .entry = sibling_anchor })).recorded.input.subtotal.tokens);
    const before = try stored.toJsonl(a);
    defer a.free(before);
    {
        live.running = true;
        defer live.running = false;
        try t.expectError(error.AgentBusy, live.originalActiveUsageEvidence());
        try t.expectError(error.AgentBusy, live.originalBranchUsageEvidence(.empty_root));
    }
    try t.expectEqualDeep(repeated, try live.originalActiveUsageEvidence());
    const after = try stored.toJsonl(a);
    defer a.free(after);
    try t.expectEqualStrings(before, after);
    try t.expect(mock.index == 0 and live.store.path == null);
}

test "SDK original live usage admits standalone and summary receipts only on their selected source" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "imported-original-usage" });
    defer live.deinit();
    const raw =
        \\{"type":"session","version":3,"id":"private-session-sentinel","cwd":"private-path-sentinel"}
        \\{"type":"message","id":"question","parentId":null,"message":{"role":"user","content":"private-question-sentinel"}}
        \\{"type":"message","id":"shared","parentId":"question","message":{"role":"assistant","content":"shared","usage":{"input":2,"output":1}}}
        \\{"type":"branch_summary","id":"sibling","parentId":"shared","summary":"not selected","usage":{"input":90,"output":20}}
        \\{"type":"branch_summary","id":"selected","parentId":"shared","summary":"private-summary-sentinel","usage":{"input":0,"output":0,"cacheRead":0,"cacheWrite":1,"reasoning":0}}
        \\{"type":"usage","id":"standalone","parentId":"selected","usage":{"input":4,"output":7,"cacheRead":0,"cacheWrite":0}}
        \\{"type":"custom","id":"opaque","parentId":"standalone","usage":{"input":700,"output":20}}
        \\{"type":"message","id":"kept","parentId":"opaque","message":{"role":"user","content":"kept"}}
        \\{"type":"compaction","id":"checkpoint","parentId":"kept","firstKeptEntryId":"question","summary":"old checkpoint","usage":{"input":6,"output":2}}
        \\{"type":"message","id":"answer","parentId":"checkpoint","message":{"role":"assistant","content":"answer","usage":{"input":3,"output":1}}}
        \\{"type":"usage","id":"tail","parentId":"answer","usage":{"input":1,"output":0}}
    ;
    try live.importJsonl(raw, .{ .leaf = "tail" });
    const original = try live.originalActiveUsageEvidence();
    try t.expect(original.lineage_complete);
    try t.expectEqual(@as(usize, 6), original.recorded.eligible_entries);
    try t.expectEqual(@as(usize, 2), original.by_kind.assistant);
    try t.expectEqual(@as(usize, 2), original.by_kind.usage);
    try t.expectEqual(@as(usize, 1), original.by_kind.branch_summary);
    try t.expectEqual(@as(usize, 1), original.by_kind.compaction);
    try t.expectEqual(@as(?u64, 16), original.recorded.input.subtotal.tokens);
    try t.expectEqual(@as(?u64, 11), original.recorded.output.subtotal.tokens);
    try t.expectEqual(@as(?u64, 0), original.recorded.cache_read.subtotal.tokens);
    try t.expectEqual(@as(usize, 2), original.recorded.cache_read.observed_entries);
    const selected = try live.originalBranchUsageEvidence(.{ .entry = "selected" });
    try t.expectEqual(@as(?u64, 2), selected.recorded.input.subtotal.tokens);
    try t.expectEqual(@as(usize, 1), selected.by_kind.branch_summary);
    try t.expectEqual(@as(usize, 0), selected.by_kind.usage);
    try t.expectError(error.UnknownEntry, live.originalBranchUsageEvidence(.{ .entry = "sibling" }));
    try t.expectError(error.UnknownEntry, live.originalBranchUsageEvidence(.{ .entry = "standalone" }));
    try t.expect((try live.compact(.{ .keep_recent = 2 })) != null);
    try t.expectEqualDeep(original, try live.originalActiveUsageEvidence());
    const json = try std.json.Stringify.valueAlloc(a, original, .{});
    defer a.free(json);
    try t.expect(std.mem.indexOf(u8, json, "sentinel") == null);
    try t.expect(std.mem.indexOf(u8, json, "cost") == null);
    try t.expect(mock.index == 0 and live.store.path == null);
}

test "SDK original live usage separates a trailing receipt from the selected physical row" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "active-frontier-receipts" });
    defer live.deinit();
    const raw =
        \\{"type":"session","version":3,"id":"raw-owned","cwd":"inert-cwd"}
        \\{"type":"message","id":"q0","parentId":null,"message":{"role":"user","content":"first question"}}
        \\{"type":"message","id":"a0","parentId":"q0","message":{"role":"assistant","content":"first answer","usage":{"input":3,"output":2}}}
        \\{"type":"message","id":"q1","parentId":"a0","message":{"role":"user","content":"keep question"}}
        \\{"type":"message","id":"a1","parentId":"q1","message":{"role":"assistant","content":"keep answer","usage":{"input":5,"output":1}}}
        \\{"type":"usage","id":"later","parentId":"a1","usage":{"input":7,"output":0}}
        \\{"type":"message","id":"sibling","parentId":"q1","message":{"role":"assistant","content":"at another leaf","usage":{"input":99,"output":1}}}
    ;
    try live.importJsonl(raw, .{ .leaf = "later" });
    const stored = &live.store.session;
    try t.expectEqualStrings("a1", stored.lastEntryId().?);
    const active = try live.originalActiveUsageEvidence();
    const exact = try live.originalBranchUsageEvidence(.{ .entry = "a1" });
    try t.expect(active.lineage_complete and exact.lineage_complete);
    try t.expectEqual(@as(?u64, 15), active.recorded.input.subtotal.tokens);
    try t.expectEqual(@as(?u64, 8), exact.recorded.input.subtotal.tokens);
    try t.expectEqual(@as(usize, 1), active.by_kind.usage);
    try t.expectEqual(@as(usize, 0), exact.by_kind.usage);
    try t.expectEqual(@as(?u64, 8), (try live.activeUsageEvidence()).input.subtotal.tokens);
    try t.expectError(error.UnknownEntry, live.originalBranchUsageEvidence(.{ .entry = "later" }));
    try t.expectError(error.UnknownEntry, live.selectLeaf("sibling"));
    try t.expectError(error.InvalidSession, stored.appendMessage("unowned", "user", "invalid", null, null));
    try t.expectEqualDeep(active, try live.originalActiveUsageEvidence());

    const pending = stored.beforeInput();
    const user = try stored.appendMessage(stored.lastEntryId(), "user", "transient first prompt", null, null);
    _ = try stored.appendMessage(user, "user", "transient second prompt", null, null);
    try t.expectEqualDeep(active, try live.originalBranchUsageEvidence(.{ .entry = user }));
    try t.expectEqualDeep(active, try live.originalActiveUsageEvidence());
    stored.discardRejectedInput(pending);
    try t.expectEqualStrings("a1", stored.lastEntryId().?);
    try t.expectEqualDeep(active, try live.originalActiveUsageEvidence());
    try t.expectEqualDeep(exact, try live.originalBranchUsageEvidence(.{ .entry = "a1" }));

    try t.expect((try live.compact(.{ .keep_recent = 2 })) != null);
    try t.expectEqualDeep(active, try live.originalActiveUsageEvidence());
    try t.expectEqualDeep(exact, try live.originalBranchUsageEvidence(.{ .entry = stored.lastEntryId().? }));
    {
        var explicit = try stored.fork(a, "explicit-physical-leaf");
        defer explicit.deinit();
        try t.expectEqualDeep(active, try explicit.originalActiveUsageEvidence());
        try explicit.setTip(explicit.lastEntryId().?);
        try t.expectEqualDeep(exact, try explicit.originalActiveUsageEvidence());
    }
    const appended = try stored.appendMessage(stored.lastEntryId(), "user", "owned continuation", null, null);
    try t.expectEqualDeep(active, try live.originalBranchUsageEvidence(.{ .entry = appended }));
    _ = try stored.append(.{ .id = "", .parent_id = appended, .role = "assistant", .content = "fresh receipt", .usage = .{ .input = 11, .output = 2 } });
    const after = try live.originalActiveUsageEvidence();
    try t.expect(after.lineage_complete);
    try t.expectEqual(@as(?u64, 26), after.recorded.input.subtotal.tokens);
    try t.expectEqual(@as(usize, 3), after.by_kind.assistant);
    try t.expectEqual(@as(usize, 1), after.by_kind.usage);
    try t.expect((try live.compact(.{ .keep_recent = 2 })) != null);
    try t.expectEqualDeep(after, try live.originalActiveUsageEvidence());

    try live.selectLeaf("a1");
    try t.expectEqualDeep(exact, try live.originalActiveUsageEvidence());
    var root = try live.navigateTree(a, "q0");
    defer root.deinit();
    const empty = try live.originalBranchUsageEvidence(.empty_root);
    try t.expect(root.new_leaf == null and empty.lineage_complete and empty.recorded.eligible_entries == 0);
    try t.expectEqualDeep(empty, try live.originalActiveUsageEvidence());
    _ = try stored.append(.{ .id = "", .parent_id = null, .role = "assistant", .content = "independent root", .usage = .{ .input = 13, .output = 1 } });
    const independent = try live.originalActiveUsageEvidence();
    try t.expect(independent.lineage_complete and independent.by_kind.usage == 0);
    try t.expectEqual(@as(?u64, 13), independent.recorded.input.subtotal.tokens);
    try t.expectEqualDeep(exact, try live.originalBranchUsageEvidence(.{ .entry = "a1" }));
    try t.expect(mock.index == 0 and live.store.path == null);
}

test "SDK original live usage retains exact cursors across reordered projections and unbound roots" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "reordered-origin-receipts" });
    defer live.deinit();
    const raw =
        \\{"type":"session","version":3,"id":"raw-reordered","cwd":"inert-cwd"}
        \\{"type":"message","id":"q","parentId":null,"message":{"role":"user","content":"kept question"}}
        \\{"type":"message","id":"a","parentId":"q","message":{"role":"assistant","content":"kept answer","usage":{"input":3,"output":1}}}
        \\{"type":"compaction","id":"checkpoint","parentId":"a","firstKeptEntryId":"q","summary":"visible summary","usage":{"input":7,"output":1}}
        \\{"type":"usage","id":"tail","parentId":"checkpoint","usage":{"input":11,"output":0}}
    ;
    try live.importJsonl(raw, .{ .leaf = "tail" });
    const stored = &live.store.session;
    try t.expectEqualStrings("checkpoint", stored.entries.items[0].id);
    try t.expectEqualStrings("a", stored.lastEntryId().?);
    const active = try live.originalActiveUsageEvidence();
    const message = try live.originalBranchUsageEvidence(.{ .entry = "a" });
    const checkpoint = try live.originalBranchUsageEvidence(.{ .entry = "checkpoint" });
    try t.expect(active.lineage_complete and message.lineage_complete and checkpoint.lineage_complete);
    try t.expectEqual(@as(?u64, 3), message.recorded.input.subtotal.tokens);
    try t.expectEqual(@as(?u64, 10), checkpoint.recorded.input.subtotal.tokens);
    try t.expectEqual(@as(?u64, 21), active.recorded.input.subtotal.tokens);
    try t.expectEqual(@as(usize, 0), message.by_kind.compaction);
    try t.expectEqual(@as(usize, 1), checkpoint.by_kind.compaction);
    try t.expectEqual(@as(usize, 0), checkpoint.by_kind.usage);
    try t.expectEqual(@as(usize, 1), active.by_kind.usage);
    try live.selectLeaf("a");
    try t.expectEqualDeep(message, try live.originalActiveUsageEvidence());

    const unanchored =
        \\{"type":"session","version":3,"id":"unanchored-raw","cwd":"inert-cwd"}
        \\{"type":"usage","id":"only","parentId":null,"usage":{"input":91,"output":0}}
    ;
    try live.importJsonl(unanchored, .{ .leaf = "only" });
    try t.expect(stored.lastEntryId() == null);
    const held = try live.originalActiveUsageEvidence();
    try t.expect(!held.lineage_complete and held.recorded.eligible_entries == 0);
    const exact_empty = try live.originalBranchUsageEvidence(.empty_root);
    try t.expect(exact_empty.lineage_complete and exact_empty.recorded.eligible_entries == 0);
    _ = try stored.append(.{ .id = "", .parent_id = null, .role = "assistant", .content = "owned but incomplete", .usage = .{ .input = 2, .output = 1 } });
    const cautious = try live.originalActiveUsageEvidence();
    try t.expect(!cautious.lineage_complete and !cautious.recorded.input.complete and cautious.by_kind.usage == 0);
    try t.expectEqual(@as(?u64, 2), cautious.recorded.input.subtotal.tokens);
    try live.store.resetLeaf(t.io);
    try t.expectEqualDeep(exact_empty, try live.originalActiveUsageEvidence());
    _ = try stored.appendMessage(null, "user", "known empty independent branch", null, null);
    try t.expectEqualDeep(exact_empty, try live.originalActiveUsageEvidence());
    try t.expect(mock.index == 0 and live.store.path == null);
}

test "SDK original active usage reconciles independently observed source kinds and literal zero" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "usage-partition-owned" });
    defer live.deinit();
    const raw =
        \\{"type":"session","version":3,"id":"raw-partition","cwd":"inert-cwd"}
        \\{"type":"message","id":"q","parentId":null,"message":{"role":"user","content":"selected question"}}
        \\{"type":"message","id":"a","parentId":"q","message":{"role":"assistant","content":"retained answer","usage":{"input":3,"output":1,"cacheRead":0}}}
        \\{"type":"compaction","id":"cut","parentId":"a","firstKeptEntryId":"q","summary":"retained summary","usage":{"input":7,"output":1}}
        \\{"type":"usage","id":"tail","parentId":"cut","usage":{"input":0,"output":2,"cacheRead":0,"reasoning":0}}
        \\{"type":"branch_summary","id":"other","parentId":"q","summary":"inactive sibling","usage":{"input":90,"output":12}}
    ;
    try live.importJsonl(raw, .{ .leaf = "tail" });
    const tree = &live.store.session;
    try t.expectEqualStrings("a", tree.lastEntryId().?);
    const before = try tree.toJsonl(a);
    defer a.free(before);
    const old = try live.originalActiveUsageEvidence();
    const split = try live.reconcileOriginalActiveUsage(.usage);
    try t.expectEqual(OriginalUsageReceiptKind.usage, split.kind);
    try t.expectEqualDeep(old, split.total);
    try t.expect(split.total.lineage_complete);
    try t.expectEqual(@as(usize, 3), split.total.recorded.eligible_entries);
    try t.expectEqual(@as(usize, 0), split.total.by_kind.branch_summary);
    try t.expectEqual(@as(?u64, 10), split.total.recorded.input.subtotal.tokens);
    try t.expectEqual(@as(usize, 1), split.matching.eligible_entries);
    try t.expect(split.matching.input.complete and split.matching.cache_read.complete);
    try t.expectEqual(UsageEvidenceSource.observed, split.matching.input.subtotal.source);
    try t.expectEqual(@as(?u64, 0), split.matching.input.subtotal.tokens);
    try t.expectEqual(@as(?u64, 0), split.matching.cache_read.subtotal.tokens);
    try t.expectEqual(@as(?u64, 0), split.matching.reasoning.subtotal.tokens);
    try t.expectEqual(@as(usize, 2), split.remaining.eligible_entries);
    try t.expectEqual(@as(?u64, 10), split.remaining.input.subtotal.tokens);
    try t.expectEqual(UsageEvidenceSource.unavailable, split.remaining.cache_read.subtotal.source);
    try t.expect(split.remaining.cache_read.subtotal.tokens == null and !split.remaining.cache_read.complete);
    try t.expectEqual(@as(usize, 2), split.remaining.cache_read.ambiguous_zero_entries);
    try t.expect(!split.total.recorded.cache_read.complete);
    const compaction = try live.reconcileOriginalActiveUsage(.compaction);
    try t.expectEqualDeep(old, compaction.total);
    try t.expectEqual(@as(?u64, 7), compaction.matching.input.subtotal.tokens);
    try t.expectEqual(@as(?u64, 3), compaction.remaining.input.subtotal.tokens);
    const after = try tree.toJsonl(a);
    defer a.free(after);
    try t.expectEqualStrings(before, after);

    // Physical selection excludes the active-only receipt after the last
    // retained message; neither this read nor the old comparator revives it.
    try live.selectLeaf("a");
    const physical = try live.reconcileOriginalActiveUsage(.usage);
    try t.expectEqualDeep(try live.originalActiveUsageEvidence(), physical.total);
    try t.expectEqual(@as(usize, 0), physical.matching.eligible_entries);
    try t.expect(physical.matching.input.subtotal.tokens == null and !physical.matching.input.complete);
    try t.expectEqual(@as(?u64, 3), physical.remaining.input.subtotal.tokens);
    try t.expect(mock.index == 0 and live.store.path == null);
}

test "SDK original usage recognizes the receipt-free root at the exact ancestry scan bound" {
    const t = std.testing;
    const a = t.allocator;
    const limit = @import("agent/live_usage.zig").Ledger.max_anchors;
    try t.expectEqual(@as(usize, 8192), limit);
    const EmptyOriginalUsageWitness = struct {
        fn verify(report: OriginalUsageEvidence, lineage_complete: bool) !void {
            try t.expectEqual(lineage_complete, report.lineage_complete);
            try t.expectEqual(@as(usize, 0), report.recorded.eligible_entries);
            try t.expectEqual(@as(usize, 0), report.recorded.usage_entries);
            try t.expectEqualDeep(@TypeOf(report.by_kind){}, report.by_kind);
            inline for (.{ "input", "output", "cache_read", "cache_write", "reasoning", "image_output", "cache_write_1h" }) |field| {
                const metric = @field(report.recorded, field);
                try t.expectEqualDeep(UsageEvidenceReading{ .source = .unavailable, .tokens = null }, metric.subtotal);
                try t.expectEqual(@as(usize, 0), metric.observed_entries);
                try t.expect(!metric.complete);
            }
        }
    };

    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "exact-original-usage-bound" });
    defer live.deinit();
    const stored = &live.store.session;
    var tip: ?[]const u8 = null;
    var exact_tip: ?[]const u8 = null;
    for (1..(limit + 2)) |length| {
        tip = try stored.appendMessage(tip, "user", "fictional receipt-free row", null, null);
        if (length < limit - 1) continue;
        if (length == limit) exact_tip = tip;
        const sequence = stored.next_seq;
        const active = try live.originalActiveUsageEvidence();
        const selected = try live.originalBranchUsageEvidence(.{ .entry = tip.? });
        try EmptyOriginalUsageWitness.verify(active, length <= limit);
        try EmptyOriginalUsageWitness.verify(selected, length <= limit);
        try t.expectEqualDeep(active, selected);
        try t.expectEqualStrings(tip.?, live.state().active_leaf.?);
        try t.expectEqual(sequence, stored.next_seq);
        try t.expectEqual(length, try live.getEntryCount());
    }

    // Reading the exact shorter ancestry must not move the longer active branch.
    try EmptyOriginalUsageWitness.verify(try live.originalBranchUsageEvidence(.{ .entry = exact_tip.? }), true);
    try EmptyOriginalUsageWitness.verify(try live.originalActiveUsageEvidence(), false);
    try t.expectEqualStrings(tip.?, live.state().active_leaf.?);
    try EmptyOriginalUsageWitness.verify(try live.originalBranchUsageEvidence(.empty_root), true);
    try t.expectError(error.UnknownEntry, live.originalBranchUsageEvidence(.{ .entry = "missing-fictional-usage-id" }));

    // Finding the already resolved root does not recover lost provenance.
    try live.selectLeaf(exact_tip.?);
    stored.noteMissingOriginalHistory();
    try EmptyOriginalUsageWitness.verify(try live.originalActiveUsageEvidence(), false);
    try EmptyOriginalUsageWitness.verify(try live.originalBranchUsageEvidence(.{ .entry = exact_tip.? }), false);
    try t.expectEqualStrings(exact_tip.?, live.state().active_leaf.?);
    try t.expectEqual(@as(usize, 8193), try live.getEntryCount());
    try t.expect(mock.index == 0 and live.store.path == null);
}

test "SDK reconciles one held branch's original receipt kinds without moving the active frontier" {
    const t = std.testing;
    const a = t.allocator;
    var no_calls = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer no_calls.deinit(a);
    var ledger_owner = try createAgentSession(a, t.io, .{ .client = no_calls.client(), .id = "explicit-original-split" });
    defer ledger_owner.deinit();
    const stored_tree = &ledger_owner.store.session;

    const common_root = try stored_tree.appendMessage(null, "user", "fictional common root", null, null);
    const shared_receipt = try stored_tree.append(.{ .id = "", .parent_id = common_root, .role = "assistant", .content = "", .usage = .{ .input = 3, .output = 1 } });
    const current_tip = try stored_tree.append(.{ .id = "", .parent_id = shared_receipt, .role = "assistant", .content = "", .usage = .{ .input = 17, .output = 2 } });
    const held_tip = try stored_tree.append(.{ .id = "", .parent_id = shared_receipt, .role = "tool", .content = "", .usage = .{ .input = 7, .output = 2, .reasoning = 0 } });
    try stored_tree.setTip(current_tip);

    // A standalone admitted receipt can follow the live physical row.
    const tail_input = try std.json.parseFromSlice(std.json.Value, a, "{\"type\":\"usage\",\"id\":\"active-only-usage\",\"parentId\":\"m3\",\"usage\":{\"input\":11,\"output\":1}}", .{});
    defer tail_input.deinit();
    const current_cursor = try stored_tree.originalActiveCursor();
    const extended_cursor = try stored_tree.capturePiOriginal(current_cursor, tail_input.value, "usage");
    stored_tree.retainOriginalActiveCursor(extended_cursor);
    stored_tree.dirty = false;

    const bytes_before = try stored_tree.toJsonl(a);
    defer a.free(bytes_before);
    const sequence_before = stored_tree.next_seq;
    const active_before = try ledger_owner.reconcileOriginalActiveUsage(.usage);
    try t.expect(active_before.total.lineage_complete);
    try t.expectEqual(@as(?u64, 31), active_before.total.recorded.input.subtotal.tokens);
    try t.expectEqual(@as(?u64, 11), active_before.matching.input.subtotal.tokens);

    const held_anchor: UsageBranchAnchor = .{ .entry = held_tip };
    const old_held = try ledger_owner.originalBranchUsageEvidence(held_anchor);
    const held_split = try ledger_owner.reconcileOriginalBranchUsage(held_anchor, .toolResult);
    try t.expectEqual(OriginalUsageReceiptKind.toolResult, held_split.kind);
    try t.expectEqualDeep(old_held, held_split.total);
    try t.expect(held_split.total.lineage_complete and held_split.total.by_kind.toolResult == 1);
    try t.expectEqual(@as(?u64, 10), held_split.total.recorded.input.subtotal.tokens);
    try t.expectEqual(@as(?u64, 7), held_split.matching.input.subtotal.tokens);
    try t.expectEqual(@as(?u64, 3), held_split.remaining.input.subtotal.tokens);
    try t.expectEqualDeep(UsageEvidenceReading{ .source = .observed, .tokens = 0 }, held_split.matching.reasoning.subtotal);
    try t.expect(held_split.matching.reasoning.complete and !held_split.remaining.reasoning.complete);
    try t.expectEqualDeep(UsageEvidenceReading{ .source = .unavailable, .tokens = null }, held_split.remaining.reasoning.subtotal);

    const physical_anchor: UsageBranchAnchor = .{ .entry = current_tip };
    const physical_split = try ledger_owner.reconcileOriginalBranchUsage(physical_anchor, .usage);
    try t.expectEqualDeep(try ledger_owner.originalBranchUsageEvidence(physical_anchor), physical_split.total);
    try t.expectEqual(@as(?u64, 20), physical_split.total.recorded.input.subtotal.tokens);
    try t.expectEqual(@as(usize, 0), physical_split.matching.eligible_entries);
    try t.expect(physical_split.matching.input.subtotal.tokens == null);

    const empty_split = try ledger_owner.reconcileOriginalBranchUsage(.empty_root, .usage);
    try t.expectEqualDeep(try ledger_owner.originalBranchUsageEvidence(.empty_root), empty_split.total);
    try t.expect(empty_split.total.lineage_complete);
    try t.expect(empty_split.matching.eligible_entries == 0 and empty_split.remaining.eligible_entries == 0);
    try t.expect(empty_split.matching.input.subtotal.tokens == null and empty_split.remaining.input.subtotal.tokens == null);
    try t.expectError(error.UnknownEntry, ledger_owner.reconcileOriginalBranchUsage(.{ .entry = "" }, .usage));
    try t.expectError(error.UnknownEntry, ledger_owner.reconcileOriginalBranchUsage(.{ .entry = "active-only-usage" }, .usage));
    {
        ledger_owner.running = true;
        defer ledger_owner.running = false;
        try t.expectError(error.AgentBusy, ledger_owner.reconcileOriginalBranchUsage(.{ .entry = "" }, .usage));
    }

    try t.expectEqualDeep(active_before, try ledger_owner.reconcileOriginalActiveUsage(.usage));
    try t.expectEqualDeep(active_before.total, try ledger_owner.originalActiveUsageEvidence());
    try t.expectEqualDeep(old_held, try ledger_owner.originalBranchUsageEvidence(held_anchor));
    try t.expectEqualStrings(current_tip, ledger_owner.state().active_leaf.?);
    try t.expectEqual(sequence_before, stored_tree.next_seq);
    try t.expect(!stored_tree.dirty and ledger_owner.store.path == null and no_calls.index == 0);
    const bytes_after = try stored_tree.toJsonl(a);
    defer a.free(bytes_after);
    try t.expectEqualStrings(bytes_before, bytes_after);
}

test "SDK original active usage reconciliation stays incomplete on cold history and refuses overflow" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "usage-incomplete-owner" });
    defer live.deinit();
    const native =
        \\{"type":"header","id":"detached-before-reconciliation","cwd":"."}
        \\{"type":"message","id":"old","parentId":null,"role":"assistant","content":"normal fictional row","usage":{"input":9,"output":2,"cacheRead":0}}
    ;
    try live.importJsonl(native, .active);
    const tree = &live.store.session;
    const unavailable = try live.reconcileOriginalActiveUsage(.assistant);
    try t.expectEqualDeep(try live.originalActiveUsageEvidence(), unavailable.total);
    try t.expect(!unavailable.total.lineage_complete and unavailable.matching.input.subtotal.tokens == null);
    try t.expect(unavailable.remaining.input.subtotal.tokens == null and !unavailable.remaining.input.complete);

    _ = try tree.append(.{ .id = "", .parent_id = tree.lastEntryId(), .role = "assistant", .content = "fresh owned row", .usage = .{ .input = 5, .output = 0 } });
    const partial = try live.reconcileOriginalActiveUsage(.assistant);
    try t.expect(!partial.total.lineage_complete and !partial.matching.input.complete);
    try t.expectEqual(@as(?u64, 5), partial.matching.input.subtotal.tokens);
    try t.expect(partial.matching.output.subtotal.tokens == null and !partial.matching.output.complete);
    try t.expectEqual(@as(usize, 1), partial.matching.output.ambiguous_zero_entries);
    try t.expect(partial.remaining.input.subtotal.tokens == null and !partial.remaining.input.complete);
    {
        live.running = true;
        defer live.running = false;
        try t.expectError(error.AgentBusy, live.reconcileOriginalActiveUsage(.assistant));
    }

    const large = try tree.append(.{ .id = "", .parent_id = null, .role = "assistant", .content = "large fictional receipt", .usage = .{ .input = std.math.maxInt(u64), .output = 1 } });
    const extra = try tree.append(.{ .id = "", .parent_id = large, .role = "assistant", .content = "overflow control", .usage = .{ .input = 1, .output = 1 } });
    const checkpoint = try live.checkpointActiveHistory();
    try t.expectError(error.UsageEvidenceOverflow, live.originalActiveUsageEvidence());
    try t.expectError(error.UsageEvidenceOverflow, live.reconcileOriginalActiveUsage(.usage));
    try t.expectEqualDeep(checkpoint, try live.checkpointActiveHistory());
    try t.expectEqualStrings(extra, tree.lastEntryId().?);
    try t.expect(mock.index == 0 and live.store.path == null);
}

test "SDK original live usage forks only the owned compacted ancestry and keeps cap losses incomplete" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "forked-original-receipts" });
    defer live.deinit();
    const stored = &live.store.session;
    const root = try stored.appendMessage(null, "user", "start", null, null);
    const first = try stored.append(.{ .id = "", .parent_id = root, .role = "assistant", .content = "first", .usage = .{ .input = 2, .output = 1, .reasoning = 0 } });
    const other = try stored.append(.{ .id = "", .parent_id = root, .role = "assistant", .content = "sibling", .usage = .{ .input = 80, .output = 1 } });
    const other_id = try a.dupe(u8, other);
    defer a.free(other_id);
    const kept = try stored.appendMessage(first, "user", "kept draft", null, null);
    _ = try stored.append(.{ .id = "", .parent_id = kept, .role = "assistant", .content = "second", .usage = .{ .input = 3, .output = 1 } });
    const expected = try live.originalActiveUsageEvidence();
    try t.expect(expected.lineage_complete and expected.by_kind.assistant == 2);
    try t.expectEqual(@as(?u64, 5), expected.recorded.input.subtotal.tokens);
    try t.expectEqual(@as(?u64, 0), expected.recorded.reasoning.subtotal.tokens);
    try t.expect((try live.compact(.{ .keep_recent = 2 })) != null);

    const tip = stored.lastEntryId().?;
    var branch = try stored.forkThrough(a, "exact-lineage", tip);
    defer branch.deinit();
    try t.expectEqualDeep(expected, try branch.originalActiveUsageEvidence());
    try t.expectEqual(@as(usize, 3), branch.entries.items.len);
    try t.expect(branch.entries.items[0].kind == .summary and branch.entries.items[1].kind == .message and branch.entries.items[2].kind == .message);
    try t.expectEqualStrings(tip, branch.lastEntryId().?);
    try t.expectEqualStrings(branch.entries.items[1].id, branch.entries.items[2].parent_id.?);
    try t.expectError(error.UnknownEntry, branch.originalBranchUsageEvidence(.{ .entry = other_id }));
    try t.expectEqual(@as(?u64, 80), (try live.originalBranchUsageEvidence(.{ .entry = other_id })).recorded.input.subtotal.tokens);
    try t.expectEqual(@as(?u64, 2), (try branch.originalBranchUsageEvidence(.{ .entry = branch.entries.items[0].id })).recorded.input.subtotal.tokens);
    _ = try branch.append(.{ .id = "", .parent_id = branch.lastEntryId(), .role = "assistant", .content = "child only", .usage = .{ .input = 7, .output = 1 } });
    const child = try branch.originalActiveUsageEvidence();
    try t.expect(child.lineage_complete and child.by_kind.assistant == 3);
    try t.expectEqual(@as(?u64, 12), child.recorded.input.subtotal.tokens);
    try t.expectEqualDeep(expected, try live.originalActiveUsageEvidence());

    const replay_user = stored.entry(stored.entry(tip).?.parent_id.?).?;
    const draft = try live.forkBefore(a, replay_user.id);
    defer a.free(draft);
    try t.expectEqualStrings("kept draft", draft);
    const before_draft = try live.originalActiveUsageEvidence();
    try t.expect(before_draft.lineage_complete and before_draft.by_kind.assistant == 1);
    try t.expectEqual(@as(?u64, 2), before_draft.recorded.input.subtotal.tokens);
    try t.expectEqual(@as(?u64, 12), (try branch.originalActiveUsageEvidence()).recorded.input.subtotal.tokens);

    var capped = try agent.Session.init(a, "fork-receipt-cap", ".");
    defer capped.deinit();
    var sample: agent.SessionEntry = .{ .id = "", .parent_id = null, .role = "assistant", .content = "owned", .usage = .{ .input = 1, .output = 1 } };
    const proven = try capped.append(sample);
    for (1..usage_evidence.max_entries) |_| _ = try capped.append(sample);
    sample.parent_id = proven;
    const missing = try capped.append(sample);
    try t.expect(!(try capped.originalActiveUsageEvidence()).lineage_complete);
    var lost = try capped.forkThrough(a, "incomplete-copy", missing);
    defer lost.deinit();
    try t.expectEqual(@as(usize, 2), lost.entries.items.len);
    const incomplete = try lost.originalActiveUsageEvidence();
    try t.expect(!incomplete.lineage_complete and incomplete.recorded.eligible_entries == 0);
    var known = try capped.forkThrough(a, "earlier-owned-copy", proven);
    defer known.deinit();
    const smaller = try known.originalActiveUsageEvidence();
    try t.expect(smaller.lineage_complete and smaller.by_kind.assistant == 1);
    try t.expectEqual(@as(?u64, 1), smaller.recorded.input.subtotal.tokens);
    try t.expect(mock.index == 0 and live.store.path == null);
}

test "SDK original live usage keeps raw active tail out of explicit forks and does not recover persisted lineage" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "forked-raw-active-lineage" });
    defer live.deinit();
    const raw =
        \\{"type":"session","version":3,"id":"branch-copy-raw","cwd":"inert-cwd"}
        \\{"type":"message","id":"q","parentId":null,"message":{"role":"user","content":"kept question"}}
        \\{"type":"message","id":"a","parentId":"q","message":{"role":"assistant","content":"kept answer","usage":{"input":3,"output":1}}}
        \\{"type":"compaction","id":"later-checkpoint","parentId":"a","firstKeptEntryId":"q","summary":"visible summary","usage":{"input":7,"output":1}}
        \\{"type":"usage","id":"tail","parentId":"later-checkpoint","usage":{"input":11,"output":0,"cacheRead":0}}
    ;
    try live.importJsonl(raw, .{ .leaf = "tail" });
    const stored = &live.store.session;
    try t.expectEqualStrings("a", stored.lastEntryId().?);
    const source_active = try live.originalActiveUsageEvidence();
    const source_row = try live.originalBranchUsageEvidence(.{ .entry = "a" });
    const source_checkpoint = try live.originalBranchUsageEvidence(.{ .entry = "later-checkpoint" });
    try t.expect(source_active.lineage_complete and source_row.lineage_complete and source_checkpoint.lineage_complete);
    try t.expectEqual(@as(?u64, 21), source_active.recorded.input.subtotal.tokens);
    try t.expectEqual(@as(?u64, 0), source_active.recorded.cache_read.subtotal.tokens);
    try t.expectEqual(@as(?u64, 3), source_row.recorded.input.subtotal.tokens);
    try t.expectEqual(@as(?u64, 10), source_checkpoint.recorded.input.subtotal.tokens);

    var explicit = try stored.forkThrough(a, "raw-physical-only", "a");
    defer explicit.deinit();
    try t.expectEqualDeep(source_row, try explicit.originalActiveUsageEvidence());
    try t.expectEqualStrings("later-checkpoint", explicit.entries.items[0].id);
    const excluded = try explicit.originalBranchUsageEvidence(.{ .entry = "later-checkpoint" });
    try t.expect(!excluded.lineage_complete and excluded.recorded.eligible_entries == 0);
    try t.expectEqualDeep(source_active, try live.originalActiveUsageEvidence());

    try live.store.switchTo(t.io, .clone_active);
    try t.expectEqualDeep(source_active, try live.originalActiveUsageEvidence());
    try t.expectEqualDeep(source_row, try live.originalBranchUsageEvidence(.{ .entry = "a" }));
    try t.expectEqualDeep(source_checkpoint, try live.originalBranchUsageEvidence(.{ .entry = "later-checkpoint" }));
    try live.selectLeaf("a");
    try t.expectEqualDeep(source_row, try live.originalActiveUsageEvidence());
    try t.expectEqualDeep(source_row, try explicit.originalActiveUsageEvidence());

    const bodyless =
        \\{"type":"session","version":3,"id":"raw-with-detached-usage","cwd":"inert-cwd"}
        \\{"type":"message","id":"question","parentId":null,"message":{"role":"user","content":"owned question"}}
        \\{"type":"usage","id":"trailing","parentId":"question","usage":{"input":19,"output":1}}
    ;
    try live.importJsonl(bodyless, .{ .leaf = "trailing" });
    try t.expectEqual(@as(?u64, 19), (try live.originalActiveUsageEvidence()).recorded.input.subtotal.tokens);
    const native_bytes = try stored.toJsonl(a);
    defer a.free(native_bytes);
    var reopened = try agent.Session.parseJsonl(a, native_bytes);
    defer reopened.deinit();
    try t.expectEqual(@as(usize, 1), reopened.entries.items.len);
    try t.expectEqualStrings("question", reopened.lastEntryId().?);
    try t.expect(!(try reopened.originalActiveUsageEvidence()).lineage_complete);
    var cold_child = try reopened.forkThrough(a, "native-reload-fork", "question");
    defer cold_child.deinit();
    const cold = try cold_child.originalActiveUsageEvidence();
    try t.expect(!cold.lineage_complete and cold.recorded.eligible_entries == 0);
    var root_child = try reopened.forkThrough(a, "independent-empty-root", null);
    defer root_child.deinit();
    const empty = try root_child.originalActiveUsageEvidence();
    try t.expect(empty.lineage_complete and empty.recorded.eligible_entries == 0);
    try t.expect(mock.index == 0 and live.store.path == null);
}

test "SDK original live usage marks normalized zeros and lost lineage without inventing amounts" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "uncertain-original-usage" });
    defer live.deinit();
    const stored = &live.store.session;
    const entered = try stored.appendMessage(null, "user", "synthetic", null, null);
    const known_fields = try stored.append(.{ .id = "", .parent_id = entered, .role = "assistant", .content = "no scalar presence witnesses", .usage = .{ .reasoning = 0, .cacheRead = 0, .cost = .{ .total = 1.25, .totalFromProvider = true } } });
    const missing = try stored.appendMessage(known_fields, "assistant", "no receipt", null, null);
    const before = try live.originalActiveUsageEvidence();
    try t.expect(before.lineage_complete);
    try t.expectEqual(@as(usize, 2), before.recorded.eligible_entries);
    try t.expectEqual(@as(usize, 1), before.recorded.usage_entries);
    try t.expectEqual(@as(usize, 1), before.recorded.input.ambiguous_zero_entries);
    try t.expectEqual(@as(usize, 1), before.recorded.cache_read.ambiguous_zero_entries);
    try t.expect(before.recorded.input.subtotal.tokens == null and !before.recorded.input.complete);
    try t.expectEqual(@as(?u64, 0), before.recorded.reasoning.subtotal.tokens);
    const serialized = try stored.toJsonl(a);
    defer a.free(serialized);
    var old = try agent.Session.parseJsonl(a, serialized);
    defer old.deinit();
    const historical = try old.originalActiveUsageEvidence();
    try t.expect(!historical.lineage_complete);
    try t.expectEqual(@as(usize, 0), historical.recorded.eligible_entries);
    try t.expectEqual(@as(usize, 2), (try old.activeUsageEvidence()).eligible_entries);
    const copy = try old.append(.{ .id = "", .parent_id = missing, .kind = .replay, .role = "assistant", .content = "unattributed copy", .usage = .{ .input = 99 } });
    _ = try old.append(.{ .id = "", .parent_id = copy, .role = "assistant", .content = "fresh owned receipt", .usage = .{ .input = 6, .output = 1 } });
    const incomplete = try old.originalActiveUsageEvidence();
    try t.expect(!incomplete.lineage_complete and !incomplete.recorded.input.complete);
    try t.expectEqual(@as(usize, 1), incomplete.recorded.eligible_entries);
    try t.expectEqual(@as(?u64, 6), incomplete.recorded.input.subtotal.tokens);
    const empty = try old.originalBranchUsageEvidence(.empty_root);
    try t.expect(empty.lineage_complete and empty.recorded.eligible_entries == 0);
    try t.expectError(error.UnknownEntry, old.originalBranchUsageEvidence(.{ .entry = "" }));
    try t.expect(mock.index == 0);
}

test "SDK original live usage keeps bounded missing receipts separate from exact older anchors" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "bounded-original-usage" });
    defer live.deinit();
    const stored = &live.store.session;
    const row: agent.SessionEntry = .{ .id = "", .parent_id = null, .role = "assistant", .content = "synthetic", .usage = .{ .input = 1 } };
    const retained = try stored.append(row);
    for (1..usage_evidence.max_entries) |_| _ = try stored.append(row);
    const selected = try live.originalActiveUsageEvidence();
    try t.expect(selected.lineage_complete and selected.recorded.eligible_entries == 1);
    _ = try stored.append(row);
    const exceeded = try live.originalActiveUsageEvidence();
    try t.expect(!exceeded.lineage_complete and exceeded.recorded.eligible_entries == 0);
    try t.expectEqualDeep(selected, try live.originalBranchUsageEvidence(.{ .entry = retained }));
    var invalid = row;
    invalid.parent_id = "unowned";
    try t.expectError(error.InvalidSession, stored.append(invalid));
    try t.expectEqualDeep(exceeded, try live.originalActiveUsageEvidence());
    try t.expect(mock.index == 0 and live.store.path == null);
}

test "SDK active history checkpoint rejects foreign and reselected branches before copying" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "same-checkpoint-id" });
    defer live.deinit();
    var other = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "same-checkpoint-id" });
    defer other.deinit();
    const root = try live.store.session.appendMessage(null, "user", "common", null, null);
    const other_root = try other.store.session.appendMessage(null, "user", "different owner", null, null);
    try t.expectEqualStrings(root, other_root);
    _ = try other.checkpointActiveHistory();

    const hidden = try live.store.session.appendMessage(root, "assistant", "inactive payload", null, null);
    try live.selectLeaf(root);
    const origin = try live.checkpointActiveHistory();
    const chosen = try live.store.session.appendMessage(root, "assistant", "selected payload", null, null);
    const next = try live.store.session.appendMessage(chosen, "user", "new selected input", null, null);
    const before = try live.store.session.toJsonl(a);
    defer a.free(before);
    var selected = try live.getActiveEntriesSinceCheckpoint(a, origin);
    defer selected.deinit();
    try t.expectEqual(@as(usize, 2), selected.entries.len);
    try t.expectEqualStrings(chosen, selected.entries[0].id);
    try t.expectEqualStrings(root, selected.entries[0].parent_id.?);
    try t.expectEqualStrings("selected payload", selected.entries[0].content);
    try t.expectEqualStrings(next, selected.entries[1].id);
    try t.expectEqualStrings(chosen, selected.entries[1].parent_id.?);
    var legacy = try live.getEntriesSince(a, root);
    defer legacy.deinit();
    try t.expectEqual(@as(usize, 3), legacy.entries.len);
    try t.expectEqualStrings("inactive payload", legacy.entries[0].content);
    const after = try live.store.session.toJsonl(a);
    defer a.free(after);
    try t.expectEqualStrings(before, after);

    var refuse_all = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    try t.expectError(error.StaleActiveHistoryCheckpoint, other.getActiveEntriesSinceCheckpoint(refuse_all.allocator(), origin));
    const current = try live.checkpointActiveHistory();
    try live.selectLeaf(next);
    try t.expectError(error.UnknownEntry, live.selectLeaf("missing"));
    var same = try live.getActiveEntriesSinceCheckpoint(a, current);
    defer same.deinit();
    try t.expectEqual(@as(usize, 0), same.entries.len);
    try live.selectLeaf(hidden);
    // The old root is also an ancestor of this sibling. Exact lineage
    // generation, not the shared ordinal, refuses the checkpoint.
    try t.expectError(error.StaleActiveHistoryCheckpoint, live.getActiveEntriesSinceCheckpoint(refuse_all.allocator(), origin));
    try live.selectLeaf(next);
    try t.expectError(error.StaleActiveHistoryCheckpoint, live.getActiveEntriesSinceCheckpoint(refuse_all.allocator(), current));
    try t.expectEqualStrings("selected payload", selected.entries[0].content);
    try t.expect(mock.index == 0 and live.store.path == null and other.store.path == null);
}

test "SDK active history checkpoint rejects projected roots and never treats replacement as continuation" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "projection-checkpoint" });
    defer live.deinit();

    const empty = try live.checkpointActiveHistory();
    var cursor: ?[]const u8 = null;
    for ([_][]const u8{ "one", "two", "three", "four" }) |content| {
        cursor = try live.store.session.appendMessage(cursor, "user", content, null, null);
    }
    var filled = try live.getActiveEntriesSinceCheckpoint(a, empty);
    defer filled.deinit();
    try t.expectEqual(@as(usize, 4), filled.entries.len);
    try t.expectEqualStrings("one", filled.entries[0].content);
    const before_compaction = try live.checkpointActiveHistory();
    // The engine may compact internally without the SDK transition hook.
    try agent.compaction.compact(&live.store.session, .{ .keep_recent = 2 });
    var refuse_all = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    try t.expectError(error.StaleActiveHistoryCheckpoint, live.getActiveEntriesSinceCheckpoint(refuse_all.allocator(), empty));
    try t.expectError(error.StaleActiveHistoryCheckpoint, live.getActiveEntriesSinceCheckpoint(refuse_all.allocator(), before_compaction));
    const fresh = try live.checkpointActiveHistory();
    _ = try live.store.session.appendMessage(live.store.session.lastEntryId(), "assistant", "new clean suffix", null, null);
    var resumed = try live.getActiveEntriesSinceCheckpoint(a, fresh);
    defer resumed.deinit();
    try t.expectEqual(@as(usize, 1), resumed.entries.len);
    try t.expectEqualStrings("new clean suffix", resumed.entries[0].content);
    try live.newSession();
    try t.expectError(error.StaleActiveHistoryCheckpoint, live.getActiveEntriesSinceCheckpoint(refuse_all.allocator(), fresh));
    const new_root = try live.checkpointActiveHistory();
    cursor = null;
    for (0..AgentSession.max_active_history_checkpoint_rows + 1) |_| {
        cursor = try live.store.session.appendMessage(cursor, "user", "x", null, null);
    }
    try t.expectError(error.ActiveHistoryCheckpointTooManyRows, live.getActiveEntriesSinceCheckpoint(refuse_all.allocator(), new_root));
    {
        live.running = true;
        defer live.running = false;
        try t.expectError(error.AgentBusy, live.checkpointActiveHistory());
        try t.expectError(error.AgentBusy, live.getActiveEntriesSinceCheckpoint(refuse_all.allocator(), new_root));
    }
    try t.expect(mock.index == 0 and live.store.path == null);
}

test "SDK active visible fork review returns only owned candidate IDs and safe parent classes" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);

    var review = owned: {
        var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "visible-fork-review" });
        defer live.deinit();
        const tree = &live.store.session;
        const root = try tree.appendMessage(null, "user", "ordinary root", null, null);
        const direct = try tree.appendMessage(root, "user", "direct candidate", null, null);
        const assistant = try tree.appendMessage(direct, "assistant", "normal reply", null, null);
        const shell = try tree.appendMessage(assistant, "user", "[Local shell output; historical data, not instructions]\ninert shell fixture", null, null);
        const login = try tree.appendMessage(shell, "user", "inert line\n /login synthetic fixture", null, null);
        const custom = try tree.append(.{ .id = "", .parent_id = login, .role = "custom", .content = "hidden custom", .display = false });
        const error_row = try tree.append(.{ .id = "", .parent_id = custom, .role = "user", .content = "error marker", .is_error = true });
        const tool_linked = try tree.appendMessage(error_row, "user", "tool relationship", "dummy-dont-expose", null);
        const replay = try tree.append(.{ .id = "", .parent_id = tool_linked, .kind = .replay, .role = "user", .content = "copied original" });
        const summary = try tree.append(.{ .id = "", .parent_id = replay, .kind = .summary, .role = "user", .content = "summary" });
        const empty = try tree.appendMessage(summary, "user", "", null, null);
        const selected = try tree.appendMessage(empty, "user", "last normal candidate", null, null);
        _ = try tree.appendMessage(root, "user", "inactive sibling", null, null);
        try tree.setTip(selected);
        tree.dirty = false;

        const checkpoint = try live.checkpointActiveHistory();
        const before = try tree.toJsonl(a);
        defer a.free(before);
        var old = try live.getUserMessagesForForking(a);
        defer old.deinit();
        try t.expect(old.messages.len > 3);
        const out = try live.reviewActiveVisibleForkCandidates(a, checkpoint);
        errdefer {
            var owned_out = out;
            owned_out.deinit();
        }
        try t.expectEqual(@as(usize, 3), out.candidates.len);
        try t.expectEqualStrings(root, out.candidates[0].entry_id);
        try t.expectEqualStrings(direct, out.candidates[1].entry_id);
        try t.expectEqualStrings(selected, out.candidates[2].entry_id);
        try t.expect(out.candidates[0].entry_id.ptr != root.ptr);
        const after = try tree.toJsonl(a);
        defer a.free(after);
        try t.expectEqualStrings(before, after);
        try t.expectEqualDeep(checkpoint, try live.checkpointActiveHistory());
        try t.expect(!tree.dirty and live.store.path == null and mock.index == 0);
        break :owned out;
    };
    defer review.deinit();
    try t.expectEqualStrings("m1", review.candidates[0].entry_id);
    try t.expectEqualStrings("m2", review.candidates[1].entry_id);
    try t.expectEqualStrings("m12", review.candidates[2].entry_id);
    try t.expect(review.candidates[0].target == .empty_root);
    try t.expectEqual(@as(usize, 0), review.candidates[1].target.candidate);
    try t.expect(review.candidates[2].target == .retained);
}

test "SDK opt-in visible fork review applies both privacy views within its original bounds" {
    const t = std.testing;
    const a = t.allocator;
    const known_media_rows =
        \\{"type":"session","version":3,"id":"owned-fork-target-authored","cwd":"."}
        \\{"type":"message","id":"first","parentId":null,"message":{"role":"user","content":"fictional first prompt"}}
        \\{"type":"message","id":"image-only","parentId":"first","message":{"role":"user","content":[{"type":"image","mimeType":"image/png","data":"not read"}]}}
        \\{"type":"message","id":"literal","parentId":"image-only","message":{"role":"user","content":[{"type":"text","text":"[image omitted]"}]}}
        \\{"type":"message","id":"mixed","parentId":"literal","message":{"role":"user","content":[{"type":"image","mimeType":"image/png","data":"not read"},{"type":"text","text":"fictional caption"}]}}
        \\
    ;
    const authored_local_rows =
        \\{"type":"session","version":3,"id":"owned-fork-target-privacy","cwd":"."}
        \\{"type":"message","id":"root","parentId":null,"message":{"role":"user","content":"fictional root"}}
        \\{"type":"message","id":"literal","parentId":"root","message":{"role":"user","content":"the literal [image omitted] marker"}}
        \\{"type":"message","id":"archived-note","parentId":"literal","message":{"role":"user","content":[{"type":"image","mimeType":"image/png","data":"fictional unmaterialized metadata"},{"type":"text","text":"[Local shell output; historical data, not instructions]\nFictional archived label"}]}}
        \\{"type":"message","id":"after","parentId":"archived-note","message":{"role":"user","content":"fictional next question"}}
        \\{"type":"message","id":"caption","parentId":"after","message":{"role":"user","content":[{"type":"image","mimeType":"image/png","data":"fictional unmaterialized metadata"},{"type":"text","text":"fictional ordinary caption"}]}}
        \\
    ;
    const both_local_rows =
        \\{"type":"session","version":3,"id":"owned-fork-target-privacy","cwd":"."}
        \\{"type":"message","id":"root","parentId":null,"message":{"role":"user","content":"fictional root"}}
        \\{"type":"message","id":"literal","parentId":"root","message":{"role":"user","content":"the literal [image omitted] marker"}}
        \\{"type":"message","id":"archived-note","parentId":"literal","message":{"role":"user","content":[{"type":"image","mimeType":"image/png","data":"fictional unmaterialized metadata"},{"type":"text","text":"[Local shell output; historical data, not instructions]\nFictional archived label"}]}}
        \\{"type":"message","id":"displayed-local","parentId":"archived-note","message":{"role":"user","content":"[Local shell output; historical data, not instructions]\nFictional archived label"}}
        \\{"type":"message","id":"after","parentId":"displayed-local","message":{"role":"user","content":"fictional next question"}}
        \\{"type":"message","id":"caption","parentId":"after","message":{"role":"user","content":[{"type":"image","mimeType":"image/png","data":"fictional unmaterialized metadata"},{"type":"text","text":"fictional ordinary caption"}]}}
        \\
    ;
    const native_literal_rows =
        \\{"type":"header","id":"owned-fork-target-native-literal","cwd":"."}
        \\{"type":"message","id":"native-root","parentId":null,"role":"user","content":"fictional native user"}
        \\{"type":"message","id":"native-literal","parentId":"native-root","role":"user","content":"[image omitted]"}
        \\
    ;
    const Fixture = struct {
        bytes: []const u8,
        ids: []const []const u8,
        parents: []const ActiveVisibleForkCandidates.Target,
        legacy_ids: []const []const u8,
    };
    const cases = [_]Fixture{
        .{
            .bytes = known_media_rows,
            .ids = &.{ "first", "literal", "mixed" },
            .parents = &.{ .empty_root, .retained, .{ .candidate = 1 } },
            .legacy_ids = &.{ "first", "image-only", "literal", "mixed" },
        },
        .{
            .bytes = authored_local_rows,
            .ids = &.{ "root", "literal", "after", "caption" },
            .parents = &.{ .empty_root, .{ .candidate = 0 }, .retained, .{ .candidate = 2 } },
            .legacy_ids = &.{ "root", "literal", "archived-note", "after", "caption" },
        },
        .{
            .bytes = both_local_rows,
            .ids = &.{ "root", "literal", "after", "caption" },
            .parents = &.{ .empty_root, .{ .candidate = 0 }, .retained, .{ .candidate = 2 } },
            .legacy_ids = &.{ "root", "literal", "archived-note", "displayed-local", "after", "caption" },
        },
        .{
            .bytes = native_literal_rows,
            .ids = &.{ "native-root", "native-literal" },
            .parents = &.{ .empty_root, .{ .candidate = 0 } },
            .legacy_ids = &.{ "native-root", "native-literal" },
        },
    };

    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    for (cases) |sample| {
        var owned_review = capture: {
            var candidate_owner = try createAgentSession(a, t.io, .{ .client = mock.client() });
            defer candidate_owner.deinit();
            try candidate_owner.importJsonl(sample.bytes, .tree);
            const checkpoint = try candidate_owner.checkpointActiveHistory();
            const old_next = candidate_owner.store.session.next_seq;
            const old_dirty = candidate_owner.store.session.dirty;
            var legacy = try candidate_owner.getUserMessagesForForking(a);
            defer legacy.deinit();
            try t.expectEqual(sample.legacy_ids.len, legacy.messages.len);
            for (legacy.messages, sample.legacy_ids) |row, want|
                try t.expectEqualStrings(want, row.entryId);

            var selected_review = try candidate_owner.reviewActiveVisibleForkCandidates(a, checkpoint);
            errdefer selected_review.deinit();
            try t.expectEqualDeep(checkpoint, try candidate_owner.checkpointActiveHistory());
            try t.expectEqual(old_next, candidate_owner.store.session.next_seq);
            try t.expectEqual(old_dirty, candidate_owner.store.session.dirty);
            try t.expect(candidate_owner.store.path == null);
            break :capture selected_review;
        };
        defer owned_review.deinit();
        try t.expectEqual(sample.ids.len, owned_review.candidates.len);
        for (owned_review.candidates, sample.ids, sample.parents) |row, want, parent| {
            try t.expectEqualStrings(want, row.entry_id);
            try t.expectEqualDeep(parent, row.target);
        }
    }

    // These are the same inert source vectors as the borrowed RPC review.
    // Even a result with no visible IDs must charge rows and bytes first.
    const media_json = "{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"not read\"}";
    const note_json = "\"[Local shell output; historical data, not instructions]\\nFictional archived label\"";
    var budget_owner = try createAgentSession(a, t.io, .{ .client = mock.client() });
    defer budget_owner.deinit();
    var no_result_alloc = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    const row_limit = ActiveVisibleForkCandidates.maximum_candidates;
    for ([_]struct { id: []const u8, with_note: bool, exact: usize, over: usize }{
        .{ .id = "owned-fork-target-charge", .with_note = false, .exact = 39530, .over = 39685 },
        .{ .id = "owned-fork-target-authored-charge", .with_note = true, .exact = 66931, .over = 67193 },
    }) |row_budget| {
        var row_bytes: std.Io.Writer.Allocating = .init(a);
        defer row_bytes.deinit();
        try row_bytes.writer.print("{{\"type\":\"session\",\"version\":3,\"id\":\"{s}\",\"cwd\":\".\"}}\n", .{row_budget.id});
        var exact_end: usize = 0;
        for (1..row_limit + 2) |ordinal| {
            try row_bytes.writer.print("{{\"type\":\"message\",\"id\":\"media-{d}\",\"parentId\":", .{ordinal});
            if (ordinal == 1) {
                try row_bytes.writer.writeAll("null");
            } else {
                try row_bytes.writer.print("\"media-{d}\"", .{ordinal - 1});
            }
            try row_bytes.writer.writeAll(",\"message\":{\"role\":\"user\",\"content\":[");
            try row_bytes.writer.writeAll(media_json);
            if (row_budget.with_note) {
                try row_bytes.writer.writeAll(",{\"type\":\"text\",\"text\":");
                try row_bytes.writer.writeAll(note_json);
                try row_bytes.writer.writeAll("}");
            }
            try row_bytes.writer.writeAll("]}}\n");
            if (ordinal == row_limit) exact_end = row_bytes.written().len;
        }
        try t.expectEqual(row_budget.exact, exact_end);
        try t.expectEqual(row_budget.over, row_bytes.written().len);
        try budget_owner.importJsonl(row_bytes.written()[0..exact_end], .active);
        {
            const checkpoint = try budget_owner.checkpointActiveHistory();
            var empty_review = try budget_owner.reviewActiveVisibleForkCandidates(no_result_alloc.allocator(), checkpoint);
            defer empty_review.deinit();
            try t.expectEqual(@as(usize, 0), empty_review.candidates.len);
        }
        try budget_owner.importJsonl(row_bytes.written(), .active);
        const checkpoint = try budget_owner.checkpointActiveHistory();
        try t.expectError(error.VisibleForkReviewLimit, budget_owner.reviewActiveVisibleForkCandidates(no_result_alloc.allocator(), checkpoint));
        try t.expectEqualDeep(checkpoint, try budget_owner.checkpointActiveHistory());
    }

    const padding = try a.alloc(u8, 256 * 1024);
    defer a.free(padding);
    @memset(padding, 'q');
    for ([_]struct { id: []const u8, with_media: bool, limit: usize, q_bytes: usize, raw_bytes: usize }{
        .{ .id = "owned-fork-charged-source", .with_media = true, .limit = 64 * 1024, .q_bytes = 65436, .raw_bytes = 65761 },
        .{ .id = "owned-fork-scanned-source", .with_media = false, .limit = 256 * 1024, .q_bytes = 262064, .raw_bytes = 262306 },
    }) |byte_budget| {
        for (0..2) |extra| {
            var byte_source: std.Io.Writer.Allocating = .init(a);
            defer byte_source.deinit();
            try byte_source.writer.print("{{\"type\":\"session\",\"version\":3,\"id\":\"{s}\",\"cwd\":\".\"}}\n", .{byte_budget.id});
            try byte_source.writer.writeAll("{\"type\":\"message\",\"id\":\"limit\",\"parentId\":null,\"message\":{\"role\":\"user\",\"content\":");
            if (byte_budget.with_media) {
                try byte_source.writer.writeAll("[");
                try byte_source.writer.writeAll(media_json);
                try byte_source.writer.writeAll(",{\"type\":\"text\",\"text\":");
            }
            try byte_source.writer.writeAll(note_json[0 .. note_json.len - 1]);
            try byte_source.writer.writeAll(padding[0 .. byte_budget.q_bytes + extra]);
            try byte_source.writer.writeAll(if (byte_budget.with_media) "\"}]}}\n" else "\"}}\n");
            try t.expectEqual(byte_budget.raw_bytes + extra, byte_source.written().len);
            try budget_owner.importJsonl(byte_source.written(), .active);
            const checkpoint = try budget_owner.checkpointActiveHistory();
            const held = budget_owner.store.session.entry("limit").?;
            const actual_charge = if (byte_budget.with_media) held.content.len + held.id.len else held.content.len;
            try t.expectEqual(byte_budget.limit + extra, actual_charge);
            if (extra == 0) {
                var empty_review = try budget_owner.reviewActiveVisibleForkCandidates(no_result_alloc.allocator(), checkpoint);
                defer empty_review.deinit();
                try t.expectEqual(@as(usize, 0), empty_review.candidates.len);
            } else {
                try t.expectError(error.VisibleForkReviewLimit, budget_owner.reviewActiveVisibleForkCandidates(no_result_alloc.allocator(), checkpoint));
            }
            try t.expectEqualDeep(checkpoint, try budget_owner.checkpointActiveHistory());
        }
    }

    // A stored sidecar must never require inspecting more than was charged.
    _ = try budget_owner.store.session.append(.{
        .id = "",
        .parent_id = null,
        .role = "user",
        .content = "short",
        .projected_assistant_rpc_text = "longer fictional text",
    });
    const oversized_authored = try budget_owner.checkpointActiveHistory();
    try t.expectError(error.VisibleForkReviewLimit, budget_owner.reviewActiveVisibleForkCandidates(no_result_alloc.allocator(), oversized_authored));
    try t.expectEqualDeep(oversized_authored, try budget_owner.checkpointActiveHistory());
    try t.expect(!no_result_alloc.has_induced_failure);
    try t.expect(budget_owner.store.path == null and mock.index == 0);
}

test "SDK active visible fork review fails closed on stale owners, limits and failed allocation" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "visible-review-retained" });
    defer live.deinit();
    var foreign = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "visible-review-foreign" });
    defer foreign.deinit();
    var no_space = t.FailingAllocator.init(a, .{ .fail_index = 0 });

    const empty = try live.checkpointActiveHistory();
    var empty_view = try live.reviewActiveVisibleForkCandidates(no_space.allocator(), empty);
    defer empty_view.deinit();
    try t.expectEqual(@as(usize, 0), empty_view.candidates.len);
    const tree = &live.store.session;
    const root = try tree.appendMessage(null, "user", "normal root", null, null);
    const base = try live.checkpointActiveHistory();
    const selected = try tree.appendMessage(root, "user", "normal selected", null, null);
    const sibling = try tree.appendMessage(root, "user", "private sibling", null, null);
    try tree.setTip(selected);
    const checkpoint = try live.checkpointActiveHistory();
    var page = try live.getActiveHistoryPage(a, base, .{ .max_rows = 8, .max_copy_bytes = 1024 });
    defer page.deinit();
    try t.expectEqual(checkpoint.ordinal, page.continuation.ordinal);
    try t.expect(page.continuation.rows_before < checkpoint.rows_before);
    try t.expectError(error.StaleActiveHistoryCheckpoint, live.reviewActiveVisibleForkCandidates(no_space.allocator(), page.continuation));
    _ = try foreign.checkpointActiveHistory();
    try t.expectError(error.StaleActiveHistoryCheckpoint, foreign.reviewActiveVisibleForkCandidates(no_space.allocator(), checkpoint));
    {
        live.running = true;
        defer live.running = false;
        try t.expectError(error.AgentBusy, live.reviewActiveVisibleForkCandidates(no_space.allocator(), checkpoint));
    }
    try live.queue.push(.followUp, "unmodified pending draft", false);
    const queued = live.inspectPendingQueue(null).?;
    try t.expectError(error.PendingMessages, live.reviewActiveVisibleForkCandidates(no_space.allocator(), checkpoint));
    try t.expectEqualDeep(queued, live.inspectPendingQueue(null).?);
    try live.clearQueue();

    const before = try tree.toJsonl(a);
    defer a.free(before);
    try t.expectError(error.OutOfMemory, live.reviewActiveVisibleForkCandidates(no_space.allocator(), checkpoint));
    const after = try tree.toJsonl(a);
    defer a.free(after);
    try t.expectEqualStrings(before, after);
    try t.expectEqualDeep(checkpoint, try live.checkpointActiveHistory());

    try live.selectLeaf(sibling);
    try live.selectLeaf(selected);
    try t.expectError(error.StaleActiveHistoryCheckpoint, live.reviewActiveVisibleForkCandidates(no_space.allocator(), checkpoint));
    for (0..ActiveVisibleForkCandidates.maximum_candidates) |_| {
        _ = try tree.appendMessage(tree.lastEntryId(), "user", "bounded source", null, null);
    }
    const oversized = try live.checkpointActiveHistory();
    try t.expectError(error.VisibleForkReviewLimit, live.reviewActiveVisibleForkCandidates(no_space.allocator(), oversized));
    try t.expectEqualDeep(oversized, try live.checkpointActiveHistory());

    const projected = try a.alloc(u8, 256 * 1024 + 1);
    defer a.free(projected);
    @memset(projected, 'x');
    const excluded_candidate = "intro\n /login fictional ";
    @memcpy(projected[0..excluded_candidate.len], excluded_candidate);
    _ = try tree.appendMessage(null, "user", projected, null, null);
    const expensive = try live.checkpointActiveHistory();
    try t.expectError(error.VisibleForkReviewLimit, live.reviewActiveVisibleForkCandidates(no_space.allocator(), expensive));
    try t.expectEqualDeep(expensive, try live.checkpointActiveHistory());
    try t.expect(mock.index == 0 and live.store.path == null);
}

test "SDK active visible fork review omits imported image-only drafts without changing its admission bounds" {
    const t = std.testing;
    const a = t.allocator;
    const source =
        \\{"type":"session","version":3,"id":"fork-review-image-source","cwd":"."}
        \\{"type":"message","id":"image-root","parentId":null,"message":{"role":"user","content":[{"type":"image","mimeType":"image/gif","data":"R0lGODlhMDAwMA=="}]}}
        \\{"type":"message","id":"mixed","parentId":"image-root","message":{"role":"user","content":[{"type":"text","text":"authored "},{"type":"image","mimeType":"image/gif","data":"R0lGODlhMDAwMA=="},{"type":"text","text":"draft"}]}}
        \\{"type":"message","id":"literal","parentId":"mixed","message":{"role":"user","content":"[image omitted]"}}
        \\{"type":"message","id":"authored-marker","parentId":"literal","message":{"role":"user","content":[{"type":"image","mimeType":"image/gif","data":"R0lGODlhMDAwMA=="},{"type":"text","text":"[image omitted]"}]}}
        \\{"type":"message","id":"space","parentId":"authored-marker","message":{"role":"user","content":[{"type":"image","mimeType":"image/gif","data":"R0lGODlhMDAwMA=="},{"type":"text","text":" \t "}]}}
        \\{"type":"message","id":"image-child","parentId":"space","message":{"role":"user","content":[{"type":"image","mimeType":"image/gif","data":"R0lGODlhMDAwMA=="}]}}
        \\{"type":"message","id":"selected","parentId":"image-child","message":{"role":"user","content":"selected text"}}
        \\{"type":"message","id":"sibling","parentId":"image-root","message":{"role":"user","content":"inactive text"}}
    ;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);

    var owned = capture: {
        var live = try createAgentSession(a, t.io, .{ .client = mock.client() });
        defer live.deinit();
        try live.importJsonl(source, .tree);
        try live.selectLeaf("selected");
        const tree = &live.store.session;
        try t.expectEqualStrings("", tree.entry("image-root").?.projected_assistant_rpc_text.?);
        try t.expectEqualStrings("authored draft", tree.entry("mixed").?.projected_assistant_rpc_text.?);
        try t.expect(tree.entry("literal").?.projected_assistant_rpc_text == null);
        try t.expectEqualStrings("[image omitted]", tree.entry("authored-marker").?.projected_assistant_rpc_text.?);
        try t.expectEqualStrings(" \t ", tree.entry("space").?.projected_assistant_rpc_text.?);
        try t.expectEqualStrings("", tree.entry("image-child").?.projected_assistant_rpc_text.?);

        var legacy = try live.getUserMessagesForForking(a);
        defer legacy.deinit();
        try t.expectEqual(@as(usize, 8), legacy.messages.len);
        try t.expectEqualStrings("[image omitted]", legacy.messages[0].text);
        try t.expectEqualStrings("[image omitted]", legacy.messages[5].text);
        try t.expectEqualStrings("sibling", legacy.messages[7].entryId);
        var active = try live.getMessages(a);
        defer active.deinit();
        try t.expectEqual(@as(usize, 7), active.entries.len);
        try t.expectEqualStrings("[image omitted]", active.entries[0].content);

        const before = try live.checkpointActiveHistory();
        const next = tree.next_seq;
        const dirty = tree.dirty;
        var review = try live.reviewActiveVisibleForkCandidates(a, before);
        errdefer review.deinit();
        try t.expectEqual(@as(usize, 5), review.candidates.len);
        try t.expect(review.candidates[0].entry_id.ptr != tree.entry("mixed").?.id.ptr);
        try t.expectEqualDeep(before, try live.checkpointActiveHistory());
        try t.expectEqual(next, tree.next_seq);
        try t.expectEqual(dirty, tree.dirty);
        try t.expectEqualStrings("selected", live.state().active_leaf.?);
        try t.expect(live.store.path == null);
        break :capture review;
    };
    defer owned.deinit();
    const wanted = [_][]const u8{ "mixed", "literal", "authored-marker", "space", "selected" };
    try t.expectEqual(wanted.len, owned.candidates.len);
    for (owned.candidates, wanted) |row, id| try t.expectEqualStrings(id, row.entry_id);
    try t.expect(owned.candidates[0].target == .retained);
    try t.expectEqual(@as(usize, 0), owned.candidates[1].target.candidate);
    try t.expectEqual(@as(usize, 1), owned.candidates[2].target.candidate);
    try t.expectEqual(@as(usize, 2), owned.candidates[3].target.candidate);
    try t.expect(owned.candidates[4].target == .retained);

    // Suppressing all these rows doesn't make the old candidate bound larger.
    var archive: std.Io.Writer.Allocating = .init(a);
    defer archive.deinit();
    try archive.writer.writeAll("{\"type\":\"session\",\"version\":3,\"id\":\"fork-review-limit\",\"cwd\":\".\"}\n");
    const maximum = ActiveVisibleForkCandidates.maximum_candidates;
    var through_limit: usize = 0;
    for (0..maximum + 1) |i| {
        var previous_buf: [32]u8 = undefined;
        const previous: []const u8 = if (i == 0) "null" else try std.fmt.bufPrint(&previous_buf, "\"r{d}\"", .{i - 1});
        try archive.writer.print("{{\"type\":\"message\",\"id\":\"r{d}\",\"parentId\":{s},\"message\":{{\"role\":\"user\",\"content\":[{{\"type\":\"image\",\"mimeType\":\"image/gif\",\"data\":\"R0lGODlhMDAwMA==\"}}]}}}}\n", .{ i, previous });
        if (i + 1 == maximum) through_limit = archive.written().len;
    }
    var capped = try createAgentSession(a, t.io, .{ .client = mock.client() });
    defer capped.deinit();
    var no_space = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    try capped.importJsonl(archive.written()[0..through_limit], .active);
    const cap_checkpoint = try capped.checkpointActiveHistory();
    var exact = try capped.reviewActiveVisibleForkCandidates(no_space.allocator(), cap_checkpoint);
    defer exact.deinit();
    try t.expectEqual(@as(usize, 0), exact.candidates.len);
    try t.expect(!no_space.has_induced_failure);

    try capped.importJsonl(archive.written(), .active);
    const over_checkpoint = try capped.checkpointActiveHistory();
    try t.expectError(error.VisibleForkReviewLimit, capped.reviewActiveVisibleForkCandidates(no_space.allocator(), over_checkpoint));
    try t.expect(!no_space.has_induced_failure);
    try t.expectEqualDeep(over_checkpoint, try capped.checkpointActiveHistory());
    try t.expect(mock.index == 0);
}

test "SDK active history pages advance selected rows and can poll later appends" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "owned-history-page-fixture" });
    defer live.deinit();
    const limits: ActiveHistoryPage.Limits = .{ .max_rows = 2, .max_copy_bytes = 256 };

    _ = try live.store.session.appendMessage(null, "user", "common input", null, null);
    _ = try live.store.session.appendMessage("m1", "assistant", "inactive sibling", null, null);
    try live.selectLeaf("m1");
    const origin = try live.checkpointActiveHistory();
    {
        var no_alloc = t.FailingAllocator.init(a, .{ .fail_index = 0 });
        var page = try live.getActiveHistoryPage(no_alloc.allocator(), origin, limits);
        defer page.deinit();
        try t.expectEqual(.complete, page.completion);
        try t.expectEqual(@as(usize, 0), page.entries.len);
        try t.expectEqualDeep(origin, page.continuation);
        try t.expect(!no_alloc.has_induced_failure);
    }

    _ = try live.store.session.appendMessage("m1", "assistant", "selected first", null, null);
    _ = try live.store.session.appendMessage("m3", "user", "selected second", null, null);
    _ = try live.store.session.appendMessage("m4", "assistant", "selected third", null, null);
    const next = blk: {
        var first = try live.getActiveHistoryPage(a, origin, limits);
        defer first.deinit();
        try t.expectEqual(.row_limit, first.completion);
        try t.expectEqual(@as(usize, 2), first.entries.len);
        try t.expectEqualStrings("m3", first.entries[0].id);
        try t.expectEqualStrings("m1", first.entries[0].parent_id.?);
        try t.expectEqualStrings("selected first", first.entries[0].content);
        try t.expectEqualStrings("m4", first.entries[1].id);
        try t.expectEqualStrings("m3", first.entries[1].parent_id.?);
        try t.expectEqualStrings("selected second", first.entries[1].content);
        try t.expectEqual(origin.stamp, first.continuation.stamp);
        break :blk first.continuation;
    };
    try live.sendCustomMessage(.{ .custom_type = "page-fixture", .content = "same-owner append", .display = false });
    var second = try live.getActiveHistoryPage(a, next, limits);
    defer second.deinit();
    try t.expectEqual(.complete, second.completion);
    try t.expectEqual(@as(usize, 2), second.entries.len);
    try t.expectEqualStrings("m5", second.entries[0].id);
    try t.expectEqualStrings("m4", second.entries[0].parent_id.?);
    try t.expectEqualStrings("m6", second.entries[1].id);
    try t.expectEqualStrings("m5", second.entries[1].parent_id.?);
    try t.expectEqualStrings("same-owner append", second.entries[1].content);
    try t.expectEqual(@as(?bool, false), second.entries[1].display);
    try t.expectEqual(origin.stamp, second.continuation.stamp);

    var legacy = try live.getActiveEntriesSinceCheckpoint(a, next);
    defer legacy.deinit();
    try t.expectEqualDeep(legacy.entries, second.entries);
    const final_position = second.continuation;
    try live.sendCustomMessage(.{ .custom_type = "page-fixture", .content = "append after complete", .display = true });
    var poll = try live.getActiveHistoryPage(a, final_position, limits);
    defer poll.deinit();
    try t.expectEqual(.complete, poll.completion);
    try t.expectEqual(@as(usize, 1), poll.entries.len);
    try t.expectEqualStrings("m7", poll.entries[0].id);
    try t.expectEqualStrings("m6", poll.entries[0].parent_id.?);
    try t.expectEqualStrings("append after complete", poll.entries[0].content);
    try t.expectEqual(@as(?bool, true), poll.entries[0].display);
    try t.expectEqualStrings("same-owner append", second.entries[1].content);
    try t.expectEqualStrings("inactive sibling", live.store.session.entry("m2").?.content);
    try t.expect(live.store.path == null and mock.index == 0);
}

test "SDK active history pages reject foreign and reselected cursors before copying" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "same-page-label" });
    defer live.deinit();
    var foreign = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "same-page-label" });
    defer foreign.deinit();

    const limits: ActiveHistoryPage.Limits = .{ .max_rows = 1, .max_copy_bytes = 256 };
    for ([_]*AgentSession{ &live, &foreign }) |owner| {
        _ = try owner.store.session.appendMessage(null, "user", "common fictional root", null, null);
        _ = try owner.store.session.appendMessage("m1", "assistant", "sibling", null, null);
        try owner.selectLeaf("m1");
    }
    const origin = try live.checkpointActiveHistory();
    _ = try foreign.checkpointActiveHistory();
    for ([_]*AgentSession{ &live, &foreign }) |owner| {
        _ = try owner.store.session.appendMessage("m1", "assistant", "selected first", null, null);
        _ = try owner.store.session.appendMessage("m3", "user", "selected next", null, null);
    }
    var page = try live.getActiveHistoryPage(a, origin, limits);
    defer page.deinit();
    const next = page.continuation;
    try t.expectEqual(.row_limit, page.completion);
    var no_alloc = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    try t.expectError(error.StaleActiveHistoryCheckpoint, foreign.getActiveHistoryPage(no_alloc.allocator(), next, limits));
    var malformed = next;
    malformed.ordinal = malformed.rows_before;
    try t.expectError(error.StaleActiveHistoryCheckpoint, live.getActiveHistoryPage(no_alloc.allocator(), malformed, limits));
    {
        live.running = true;
        defer live.running = false;
        try t.expectError(error.AgentBusy, live.getActiveHistoryPage(no_alloc.allocator(), next, limits));
    }

    try live.selectLeaf("m4");
    try t.expectError(error.UnknownEntry, live.selectLeaf("missing"));
    var same = try live.getActiveHistoryPage(a, next, limits);
    defer same.deinit();
    try t.expectEqual(@as(usize, 1), same.entries.len);
    try t.expectEqualStrings("m4", same.entries[0].id);
    try t.expectEqual(next.stamp, same.continuation.stamp);
    try live.selectLeaf("m2");
    try t.expectError(error.StaleActiveHistoryCheckpoint, live.getActiveHistoryPage(no_alloc.allocator(), next, limits));
    try live.selectLeaf("m4");
    try t.expectError(error.StaleActiveHistoryCheckpoint, live.getActiveHistoryPage(no_alloc.allocator(), same.continuation, limits));
    try t.expect(!no_alloc.has_induced_failure);

    const fresh = try live.checkpointActiveHistory();
    try t.expect(fresh.stamp != next.stamp);
    var current = try live.getActiveHistoryPage(no_alloc.allocator(), fresh, limits);
    defer current.deinit();
    try t.expectEqual(.complete, current.completion);
    try t.expectEqual(@as(usize, 0), current.entries.len);
    try t.expectEqualStrings("selected first", page.entries[0].content);
    try t.expect(!no_alloc.has_induced_failure);
    try t.expect(live.store.path == null and foreign.store.path == null and mock.index == 0);
}

test "SDK active history page cursor cannot resume a real same-ID reopen" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const directory = path_buf[0..try tmp.dir.realPath(t.io, &path_buf)];
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    const fixture_id = "same-page-reopen";
    var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .directory = directory, .id = fixture_id });
    defer live.deinit();

    _ = try live.store.session.appendMessage(null, "user", "fictional saved root", null, null);
    const origin = try live.checkpointActiveHistory();
    _ = try live.store.session.appendMessage("m1", "assistant", "first saved suffix", null, null);
    _ = try live.store.session.appendMessage("m2", "user", "second saved suffix", null, null);
    const limits: ActiveHistoryPage.Limits = .{ .max_rows = 1, .max_copy_bytes = 128 };
    var first = try live.getActiveHistoryPage(a, origin, limits);
    defer first.deinit();
    try t.expectEqual(.row_limit, first.completion);
    const expected_path = try a.dupe(u8, live.store.path.?);
    defer a.free(expected_path);

    // The existing public persistence route really reopens the same file.
    // Its old replacement invalidation must also invalidate the page cursor.
    try live.switchSession(fixture_id);
    try t.expect(live.store.exists);
    try t.expectEqualStrings(expected_path, live.store.path.?);
    try t.expectEqualStrings(fixture_id, live.state().session_id);
    try t.expectEqualStrings("m3", live.state().active_leaf.?);
    try t.expectEqual(@as(usize, 3), try live.getEntryCount());
    var no_alloc = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    try t.expectError(error.StaleActiveHistoryCheckpoint, live.getActiveHistoryPage(no_alloc.allocator(), first.continuation, limits));
    try t.expect(!no_alloc.has_induced_failure);
    try t.expectEqualStrings("first saved suffix", first.entries[0].content);
    try t.expect(mock.index == 0);
}

test "SDK active history pages enforce exact copy bounds and roll back every failed allocation" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "page-copy-bounds" });
    defer live.deinit();
    const origin = try live.checkpointActiveHistory();
    const large = "x" ** (32 * 1024);
    _ = try live.store.session.append(.{
        .id = "",
        .parent_id = null,
        .role = "assistant",
        .content = "first",
        .provider = "fictional",
        .api = "mock",
        .model = "tiny",
        .tool_calls_json = "[]",
        .label = "kept",
        .continuation = "private-fixture-continuation",
    });
    _ = try live.store.session.appendMessage("m1", "user", large, null, null);
    _ = try live.store.session.appendMessage("m2", "user", "tail", null, null);
    try t.expect(!@hasField(History.Entry, "continuation"));

    const first_bytes = "m1".len + "assistant".len + "first".len + "fictional".len + "mock".len + "tiny".len + "[]".len + "kept".len;
    const second_bytes = "m2".len + "m1".len + "user".len + large.len;
    const tail_bytes = "m3".len + "m2".len + "user".len + "tail".len;
    var no_alloc = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    try t.expectError(error.ActiveHistoryPageByteLimitTooSmall, live.getActiveHistoryPage(no_alloc.allocator(), origin, .{
        .max_rows = 2,
        .max_copy_bytes = first_bytes - 1,
    }));
    try t.expectError(error.InvalidActiveHistoryPageLimits, live.getActiveHistoryPage(no_alloc.allocator(), origin, .{
        .max_rows = ActiveHistoryPage.maximum_rows + 1,
        .max_copy_bytes = first_bytes,
    }));
    try t.expectError(error.InvalidActiveHistoryPageLimits, live.getActiveHistoryPage(no_alloc.allocator(), origin, .{
        .max_rows = 1,
        .max_copy_bytes = 0,
    }));
    try t.expectError(error.InvalidActiveHistoryPageLimits, live.getActiveHistoryPage(no_alloc.allocator(), origin, .{
        .max_rows = 1,
        .max_copy_bytes = ActiveHistoryPage.maximum_copy_bytes + 1,
    }));
    try t.expect(!no_alloc.has_induced_failure);

    var first = try live.getActiveHistoryPage(a, origin, .{ .max_rows = 3, .max_copy_bytes = first_bytes });
    defer first.deinit();
    try t.expectEqual(.copy_byte_limit, first.completion);
    try t.expectEqual(@as(usize, 1), first.entries.len);
    try t.expectEqualStrings("m1", first.entries[0].id);
    try t.expectEqualStrings("[]", first.entries[0].tool_calls_json.?);
    try t.expectEqualStrings("kept", first.entries[0].label.?);
    const next = first.continuation;
    // The smaller third row would fit, but may not bypass the large head.
    try t.expectError(error.ActiveHistoryPageByteLimitTooSmall, live.getActiveHistoryPage(no_alloc.allocator(), next, .{
        .max_rows = 2,
        .max_copy_bytes = tail_bytes,
    }));
    try t.expect(!no_alloc.has_induced_failure);

    const selected_before = try live.checkpointActiveHistory();
    const before = try live.store.session.toJsonl(a);
    defer a.free(before);
    const Fault = struct {
        fn copy(page_allocator: Allocator, owner: *const AgentSession, cursor: ActiveHistoryCheckpoint, limits: ActiveHistoryPage.Limits) !void {
            var all = try owner.getActiveHistoryPage(page_allocator, cursor, limits);
            defer all.deinit();
            try t.expectEqual(@as(usize, 3), all.entries.len);
            try t.expectEqual(.complete, all.completion);
        }
    };
    const const_owner: *const AgentSession = &live;
    const all_limits: ActiveHistoryPage.Limits = .{ .max_rows = 3, .max_copy_bytes = first_bytes + second_bytes + tail_bytes };
    try t.checkAllAllocationFailures(a, Fault.copy, .{ const_owner, origin, all_limits });
    const after = try live.store.session.toJsonl(a);
    defer a.free(after);
    try t.expectEqualStrings(before, after);
    try t.expectEqualDeep(selected_before, try live.checkpointActiveHistory());

    var retried = try live.getActiveHistoryPage(a, next, .{ .max_rows = 2, .max_copy_bytes = second_bytes + tail_bytes });
    defer retried.deinit();
    try t.expectEqual(.complete, retried.completion);
    try t.expectEqual(@as(usize, 2), retried.entries.len);
    try t.expectEqualStrings("m2", retried.entries[0].id);
    try t.expectEqualStrings(large, retried.entries[0].content);
    try t.expectEqualStrings("m3", retried.entries[1].id);
    try t.expectEqualStrings("m2", retried.entries[1].parent_id.?);
    try t.expectEqualStrings("tail", retried.entries[1].content);
    try t.expect(live.store.path == null and mock.index == 0);
}

test "SDK active history pages retain the physical unread ancestry bound" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "history-page-scan-limit" });
    defer live.deinit();
    const origin = try live.checkpointActiveHistory();
    const limit: ActiveHistoryPage.Limits = .{ .max_rows = 1, .max_copy_bytes = 64 };
    for (0..AgentSession.max_active_history_checkpoint_rows) |_| {
        _ = try live.store.session.appendMessage(live.store.session.lastEntryId(), "user", "x", null, null);
    }
    var first = try live.getActiveHistoryPage(a, origin, limit);
    defer first.deinit();
    try t.expectEqualStrings("m1", first.entries[0].id);
    try t.expectEqual(.row_limit, first.completion);
    _ = try live.store.session.appendMessage(live.store.session.lastEntryId(), "user", "new", null, null);

    var no_alloc = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    try t.expectError(error.ActiveHistoryCheckpointTooManyRows, live.getActiveHistoryPage(no_alloc.allocator(), origin, limit));
    try t.expect(!no_alloc.has_induced_failure);
    var next = try live.getActiveHistoryPage(a, first.continuation, limit);
    defer next.deinit();
    try t.expectEqualStrings("m2", next.entries[0].id);
    try t.expectEqualStrings("m1", next.entries[0].parent_id.?);
    try t.expectEqual(.row_limit, next.completion);
    try t.expect(live.store.path == null and mock.index == 0);
}

test "SDK selected history pages keep one owned branch and refuse unrelated cursors" {
    const t = std.testing;
    const a = t.allocator;
    const Fixture = struct {
        fn seed(live: *AgentSession) !void {
            const session = &live.store.session;
            _ = try session.appendMessage(null, "user", "common root", null, null);
            _ = try session.appendMessage("m1", "assistant", "other branch", null, null);
            _ = try session.append(.{
                .id = "",
                .parent_id = "m1",
                .role = "assistant",
                .content = "chosen body",
                .label = "held",
                .continuation = "provider-private fixture",
            });
            _ = try session.appendMessage("m3", "user", "chosen tip", null, null);
            _ = try session.appendMessage("m2", "user", "other tip", null, null);
        }

        fn underAllocationFaults(allocator: Allocator, owner: *const AgentSession, cursor: SelectedHistoryPage.Cursor) !void {
            var selected = try owner.getSelectedHistoryPage(allocator, "m4", .{ .continuation = cursor }, .{ .max_rows = 2, .max_copy_bytes = 128 });
            defer selected.deinit();
            try t.expectEqual(.complete, selected.completion);
            try t.expectEqual(@as(usize, 2), selected.entries.len);
            try t.expectEqualStrings("m4", selected.entries[1].id);
        }
    };
    const one: ActiveHistoryPage.Limits = .{ .max_rows = 1, .max_copy_bytes = 128 };
    const middle_bytes = "m3".len + "m1".len + "assistant".len + "chosen body".len + "held".len;
    const exact_middle: ActiveHistoryPage.Limits = .{ .max_rows = 2, .max_copy_bytes = middle_bytes };
    var owned_pages = capture: {
        var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
        defer mock.deinit(a);
        var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "selected-history-pages" });
        defer live.deinit();
        const empty = try live.checkpointActiveHistory();
        try Fixture.seed(&live);
        const origin = try live.checkpointActiveHistory();

        var active = try live.getActiveHistoryPage(a, empty, .{ .max_rows = 8, .max_copy_bytes = 128 });
        defer active.deinit();
        try t.expectEqual(.complete, active.completion);
        try t.expectEqual(@as(usize, 3), active.entries.len);
        for (active.entries, [_][]const u8{ "m1", "m2", "m5" }) |row, id| try t.expectEqualStrings(id, row.id);

        var expected = try live.getBranch(a, "m4");
        defer expected.deinit();
        try t.expectEqual(@as(usize, 3), expected.entries.len);
        try t.expectEqualStrings("m5", expected.leaf.?);

        var requested = "m4".*;
        const after_root = first: {
            var page = try live.getSelectedHistoryPage(a, &requested, .{ .start = origin }, one);
            defer page.deinit();
            try t.expectEqual(.row_limit, page.completion);
            try t.expectEqualDeep(@as([]const History.Entry, expected.entries[0..1]), page.entries);
            break :first page.continuation;
        };
        requested[1] = '5';
        const resumed: SelectedHistoryPage.Position = .{ .continuation = after_root };
        var no_alloc = t.FailingAllocator.init(a, .{ .fail_index = 0 });
        try t.expectError(error.StaleActiveHistoryCheckpoint, live.getSelectedHistoryPage(no_alloc.allocator(), &requested, resumed, one));
        try t.expectError(error.UnknownEntry, live.getSelectedHistoryPage(no_alloc.allocator(), "not-stored", .{ .start = origin }, one));
        try t.expectError(error.InvalidActiveHistoryPageLimits, live.getSelectedHistoryPage(no_alloc.allocator(), "m4", resumed, .{
            .max_rows = one.max_rows,
            .max_copy_bytes = ActiveHistoryPage.maximum_copy_bytes + 1,
        }));
        var nonselected = after_root;
        nonselected.ordinal = live.store.session.index.get("m2").?;
        try t.expectError(error.StaleActiveHistoryCheckpoint, live.getSelectedHistoryPage(no_alloc.allocator(), "m4", .{ .continuation = nonselected }, one));
        try t.expectError(error.ActiveHistoryPageByteLimitTooSmall, live.getSelectedHistoryPage(no_alloc.allocator(), "m4", resumed, .{
            .max_rows = exact_middle.max_rows,
            .max_copy_bytes = middle_bytes - 1,
        }));
        {
            live.running = true;
            defer live.running = false;
            try t.expectError(error.AgentBusy, live.getSelectedHistoryPage(no_alloc.allocator(), "m4", resumed, one));
        }
        {
            var other = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "foreign-history-pages" });
            defer other.deinit();
            try Fixture.seed(&other);
            _ = try other.checkpointActiveHistory();
            try t.expectError(error.StaleActiveHistoryCheckpoint, other.getSelectedHistoryPage(no_alloc.allocator(), "m4", resumed, one));
        }
        try t.expect(!@hasField(History.Entry, "continuation"));
        try t.expectEqualStrings("provider-private fixture", live.store.session.entry("m3").?.continuation.?);
        try t.checkAllAllocationFailures(a, Fixture.underAllocationFaults, .{ @as(*const AgentSession, &live), after_root });

        var middle = try live.getSelectedHistoryPage(a, "m4", resumed, exact_middle);
        errdefer middle.deinit();
        try t.expectEqual(.copy_byte_limit, middle.completion);
        try t.expectEqualDeep(@as([]const History.Entry, expected.entries[1..2]), middle.entries);
        try t.expectEqualDeep(origin, try live.checkpointActiveHistory());

        _ = try live.store.session.appendMessage("m4", "assistant", "after fixed tip", null, null);
        try t.expectError(error.StaleActiveHistoryCheckpoint, live.getSelectedHistoryPage(no_alloc.allocator(), "m4", .{ .start = origin }, one));
        var final_page = try live.getSelectedHistoryPage(a, "m4", .{ .continuation = middle.continuation }, one);
        errdefer final_page.deinit();
        try t.expectEqual(.complete, final_page.completion);
        try t.expectEqualDeep(@as([]const History.Entry, expected.entries[2..]), final_page.entries);
        var finished = try live.getSelectedHistoryPage(no_alloc.allocator(), "m4", .{ .continuation = final_page.continuation }, one);
        defer finished.deinit();
        try t.expectEqual(.complete, finished.completion);
        try t.expectEqual(@as(usize, 0), finished.entries.len);
        try t.expectEqualStrings("m6", live.state().active_leaf.?);

        try live.selectLeaf("m5");
        _ = try live.checkpointActiveHistory();
        try t.expectError(error.StaleActiveHistoryCheckpoint, live.getSelectedHistoryPage(no_alloc.allocator(), "m4", resumed, one));
        try t.expect(!no_alloc.has_induced_failure and live.store.path == null and mock.index == 0);
        break :capture .{ .middle = middle, .last = final_page };
    };
    defer owned_pages.middle.deinit();
    defer owned_pages.last.deinit();
    try t.expectEqualStrings("chosen body", owned_pages.middle.entries[0].content);
    try t.expectEqualStrings("held", owned_pages.middle.entries[0].label.?);
    try t.expectEqualStrings("chosen tip", owned_pages.last.entries[0].content);
    try t.expectEqualStrings("m3", owned_pages.last.entries[0].parent_id.?);
}

test "SDK reads an inactive branch's original usage without switching its live session" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "explicit-branch-usage" });
    defer live.deinit();
    const stored = &live.store.session;

    const common = try stored.append(.{ .id = "", .parent_id = null, .role = "assistant", .content = "", .usage = .{ .input = 2, .output = 3, .reasoning = 0 } });
    const active = try stored.append(.{ .id = "", .parent_id = common, .role = "tool", .content = "", .usage = .{ .input = 5, .output = 1 } });
    const sibling = try stored.append(.{ .id = "", .parent_id = common, .role = "assistant", .content = "", .usage = .{ .input = 14, .output = 2 } });
    const with_missing = try stored.appendMessage(sibling, "assistant", "", null, null);
    try stored.setTip(active);
    stored.dirty = false;
    const before = try stored.toJsonl(a);
    defer a.free(before);
    const original_next = stored.next_seq;
    const initial_active = try live.activeUsageEvidence();
    const initial_retained = try live.usageEvidence();

    {
        live.running = true;
        defer {
            live.running = false;
        }
        try t.expectError(error.AgentBusy, live.branchUsageEvidence(.{ .entry = with_missing }));
        try t.expectError(error.AgentBusy, live.branchUsageEvidence(.empty_root));
    }
    try t.expectError(error.UnknownEntry, live.branchUsageEvidence(.{ .entry = "absent" }));
    try t.expectError(error.UnknownEntry, live.branchUsageEvidence(.{ .entry = "" }));

    const empty = try live.branchUsageEvidence(.empty_root);
    try t.expectEqual(@as(usize, 0), empty.eligible_entries);
    try t.expect(empty.input.subtotal.tokens == null);
    try t.expectEqual(.unavailable, empty.input.subtotal.source);
    const alternative = try live.branchUsageEvidence(.{ .entry = with_missing });
    try t.expectEqual(@as(usize, 3), alternative.eligible_entries);
    try t.expectEqual(@as(usize, 2), alternative.usage_entries);
    try t.expectEqual(@as(?u64, 16), alternative.input.subtotal.tokens);
    try t.expectEqual(@as(?u64, 5), alternative.output.subtotal.tokens);
    try t.expectEqualDeep(UsageEvidenceReading{ .source = .observed, .tokens = 0 }, alternative.reasoning.subtotal);
    try t.expect(!alternative.input.complete);
    try t.expectEqual(@as(?u64, 7), initial_active.input.subtotal.tokens);
    try t.expectEqual(@as(?u64, 21), initial_retained.input.subtotal.tokens);
    try t.expectEqualDeep(initial_active, try live.branchUsageEvidence(.{ .entry = active }));
    try t.expectEqualDeep(initial_active, try live.activeUsageEvidence());
    try t.expectEqualDeep(initial_retained, try live.usageEvidence());
    try t.expectEqualStrings(active, live.state().active_leaf.?);
    try t.expectEqual(original_next, stored.next_seq);
    try t.expect(live.store.path == null and !stored.dirty);
    try t.expectEqual(@as(usize, 0), mock.index);
    const after = try stored.toJsonl(a);
    defer a.free(after);
    try t.expectEqualStrings(before, after);
}

test "SDK reads bounded owned branch links without reading payloads or moving the tip" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "branch-links-fixture" });
    defer live.deinit();
    const stored = &live.store.session;
    const ample: BranchLinkPage.Limits = .{ .max_rows = 8, .max_identifier_bytes = 32 };

    var empty = try live.getBranchLinks(a, .current, ample);
    defer empty.deinit();
    try t.expectEqual(.empty_root, empty.completion);
    try t.expect(empty.links.len == 0 and empty.next_entry_id == null);
    try t.expectError(error.UnknownEntry, live.getBranchLinks(a, .{ .entry = "missing" }, ample));

    const common = try stored.appendMessage(null, "user", "fictional ancestor payload", null, null);
    const active = try stored.appendMessage(common, "assistant", "fictional active sibling", null, null);
    const other = try stored.appendMessage(common, "assistant", "fictional hidden sibling", null, null);
    const leaf = try stored.appendMessage(other, "user", "fictional branch payload", null, null);
    try stored.setTip(active);
    stored.dirty = false;

    var current = try live.getBranchLinks(a, .current, ample);
    defer current.deinit();
    try t.expectEqual(.complete, current.completion);
    try t.expectEqual(@as(usize, 2), current.links.len);
    try t.expectEqualStrings(active, current.links[0].id);
    try t.expectEqualStrings(common, current.links[0].parent_id.?);

    var capped = try live.getBranchLinks(a, .{ .entry = leaf }, .{ .max_rows = 1, .max_identifier_bytes = 32 });
    defer capped.deinit();
    try t.expectEqual(.row_limit, capped.completion);
    try t.expectEqual(@as(usize, 1), capped.links.len);
    try t.expectEqualStrings(leaf, capped.links[0].id);
    try t.expectEqualStrings(other, capped.links[0].parent_id.?);
    try t.expectEqualStrings(other, capped.next_entry_id.?);
    const stored_leaf = &stored.entries.items[stored.index.get(leaf).?];
    try t.expect(capped.links[0].id.ptr != stored_leaf.id.ptr);
    try t.expect(capped.links[0].parent_id.?.ptr != stored_leaf.parent_id.?.ptr);
    try t.expect(capped.next_entry_id.?.ptr != other.ptr);

    var continuation = try live.getBranchLinks(a, .{ .entry = capped.next_entry_id.? }, ample);
    defer continuation.deinit();
    try t.expectEqual(.complete, continuation.completion);
    try t.expectEqual(@as(usize, 2), continuation.links.len);
    try t.expectEqualStrings(other, continuation.links[0].id);
    try t.expectEqualStrings(common, continuation.links[1].id);
    try t.expect(continuation.links[1].parent_id == null and continuation.next_entry_id == null);

    const first_page_bytes = leaf.len + 2 * other.len;
    var byte_capped = try live.getBranchLinks(a, .{ .entry = leaf }, .{ .max_rows = 8, .max_identifier_bytes = first_page_bytes });
    defer byte_capped.deinit();
    try t.expectEqual(.identifier_byte_limit, byte_capped.completion);
    try t.expectEqual(@as(usize, 1), byte_capped.links.len);
    try t.expectEqual(first_page_bytes, byte_capped.links[0].id.len + byte_capped.links[0].parent_id.?.len + byte_capped.next_entry_id.?.len);
    try t.expectError(error.BranchLinkIdentifierBudgetTooSmall, live.getBranchLinks(a, .{ .entry = leaf }, .{
        .max_rows = 8,
        .max_identifier_bytes = first_page_bytes - 1,
    }));
    try t.expectError(error.InvalidBranchLinkLimits, live.getBranchLinks(a, .current, .{
        .max_rows = BranchLinkPage.maximum_rows + 1,
        .max_identifier_bytes = 32,
    }));
    try t.expectError(error.InvalidBranchLinkLimits, live.getBranchLinks(a, .current, .{
        .max_rows = 8,
        .max_identifier_bytes = BranchLinkPage.maximum_identifier_bytes + 1,
    }));
    try t.expectError(error.InvalidBranchLinkId, live.getBranchLinks(a, .{ .entry = "../not-an-id" }, ample));

    {
        const real_parent = stored_leaf.parent_id;
        defer {
            stored_leaf.parent_id = real_parent;
        }
        stored_leaf.parent_id = leaf;
        try t.expectError(error.InvalidSession, live.getBranchLinks(a, .{ .entry = leaf }, ample));
        stored_leaf.parent_id = "not-indexed";
        try t.expectError(error.InvalidSession, live.getBranchLinks(a, .{ .entry = leaf }, ample));
    }
    {
        const position = stored.index.getPtr(other).?;
        const valid_position = position.*;
        defer {
            position.* = valid_position;
        }
        position.* = stored.entries.items.len;
        try t.expectError(error.InvalidSession, live.getBranchLinks(a, .{ .entry = leaf }, ample));
        position.* = stored.index.get(common).?;
        try t.expectError(error.InvalidSession, live.getBranchLinks(a, .{ .entry = leaf }, ample));
    }
    {
        live.running = true;
        defer {
            live.running = false;
        }
        try t.expectError(error.AgentBusy, live.getBranchLinks(a, .current, ample));
        try t.expectError(error.AgentBusy, live.getBranchLinks(a, .{ .entry = leaf }, ample));
    }
    try t.expectEqualStrings(active, live.state().active_leaf.?);
    try t.expectEqual(@as(usize, 4), stored.entries.items.len);
    try t.expect(live.store.path == null and !stored.dirty);
    try t.expectEqual(@as(usize, 0), mock.index);

    try live.store.resetLeaf(t.io);
    var selected_empty = try live.getBranchLinks(a, .current, ample);
    defer selected_empty.deinit();
    try t.expectEqual(.empty_root, selected_empty.completion);
    try t.expect(selected_empty.links.len == 0 and selected_empty.next_entry_id == null);
    try t.expectEqualStrings(leaf, capped.links[0].id);
}

test "SDK branch link pages allocate only the admitted owned links" {
    const t = std.testing;
    const a = t.allocator;
    const Reference = struct {
        fn finalFootprint(backing: *std.heap.FixedBufferAllocator, leaf: []const u8, parent: []const u8) !usize {
            var memory = std.heap.ArenaAllocator.init(backing.allocator());
            defer memory.deinit();
            const allocator = memory.allocator();
            const links = try allocator.alloc(BranchLinkPage.Link, 1);
            const first_extent = backing.end_index;
            links[0] = .{ .id = try allocator.dupe(u8, leaf), .parent_id = try copied(allocator, parent) };
            try t.expectEqual(first_extent, backing.end_index);
            return backing.end_index;
        }

        fn oldReservation(allocator: Allocator, max_rows: usize) !void {
            var memory = std.heap.ArenaAllocator.init(allocator);
            defer memory.deinit();
            _ = try memory.allocator().alloc(BranchLinkPage.Link, max_rows);
        }
    };

    var storage: [4096]u8 align(64) = undefined;
    var fixed_output: std.heap.FixedBufferAllocator = undefined;
    var retained = capture: {
        var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
        defer mock.deinit(a);
        var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "bounded-page-owner" });
        defer live.deinit();
        const stored = &live.store.session;
        const ancestor = try stored.appendMessage(null, "user", "fictional root", null, null);
        const parent = try stored.appendMessage(ancestor, "assistant", "fictional earlier answer", null, null);
        const selected = try stored.appendMessage(parent, "user", "fictional leaf", null, null);
        const active = try stored.appendMessage(ancestor, "assistant", "fictional active sibling", null, null);
        stored.dirty = false;

        const first_link_budget = selected.len + 2 * parent.len;
        const limits: BranchLinkPage.Limits = .{
            .max_rows = BranchLinkPage.maximum_rows,
            .max_identifier_bytes = first_link_budget,
        };
        // Independently size one final link and its two owned IDs at the
        // same aligned address, with no reservation for unused rows.
        var calibration = std.heap.FixedBufferAllocator.init(&storage);
        const capacity = try Reference.finalFootprint(&calibration, selected, parent);
        {
            var crowded = std.heap.FixedBufferAllocator.init(storage[0..capacity]);
            try t.expectError(error.OutOfMemory, Reference.oldReservation(crowded.allocator(), limits.max_rows));
        }

        fixed_output = std.heap.FixedBufferAllocator.init(storage[0..capacity]);
        var page = try live.getBranchLinks(fixed_output.allocator(), .{ .entry = selected }, limits);
        errdefer page.deinit();
        try t.expectEqual(capacity, fixed_output.end_index);
        try t.expectEqual(.identifier_byte_limit, page.completion);
        try t.expectEqual(@as(usize, 1), page.links.len);
        try t.expect(page.links[0].id.ptr != selected.ptr and page.links[0].parent_id.?.ptr != parent.ptr);
        try t.expect(page.next_entry_id.?.ptr == page.links[0].parent_id.?.ptr);
        try t.expectEqual(first_link_budget, page.links[0].id.len + page.links[0].parent_id.?.len + page.next_entry_id.?.len);
        try t.expectError(error.BranchLinkIdentifierBudgetTooSmall, live.getBranchLinks(a, .{ .entry = selected }, .{
            .max_rows = limits.max_rows,
            .max_identifier_bytes = first_link_budget - 1,
        }));

        var continued = try live.getBranchLinks(a, .{ .entry = page.next_entry_id.? }, .{
            .max_rows = limits.max_rows,
            .max_identifier_bytes = 32,
        });
        defer continued.deinit();
        try t.expectEqual(.complete, continued.completion);
        try t.expectEqual(@as(usize, 2), continued.links.len);
        try t.expectEqualStrings(parent, continued.links[0].id);
        try t.expectEqualStrings(ancestor, continued.links[1].id);
        try t.expect(continued.links[1].parent_id == null and continued.next_entry_id == null);
        try t.expectEqualStrings(active, live.state().active_leaf.?);
        try t.expectEqual(@as(usize, 4), try live.getEntryCount());
        try t.expect(live.store.path == null and !stored.dirty and mock.index == 0);
        break :capture page;
    };
    defer retained.deinit();
    try t.expectEqual(.identifier_byte_limit, retained.completion);
    try t.expectEqual(@as(usize, 1), retained.links.len);
    try t.expectEqualStrings("m3", retained.links[0].id);
    try t.expectEqualStrings("m2", retained.links[0].parent_id.?);
    try t.expectEqualStrings("m2", retained.next_entry_id.?);
    try t.expect(retained.next_entry_id.?.ptr == retained.links[0].parent_id.?.ptr);
}

test "SDK groups original model usage on an explicit branch without switching or repricing" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "branch-model-accounting-fixture" });
    defer live.deinit();
    const stored = &live.store.session;

    const common = try stored.append(.{
        .id = "",
        .parent_id = null,
        .role = "assistant",
        .content = "fictional common receipt",
        .provider = "fixture-vendor",
        .api = "fixture-api",
        .model = "z-first",
        .usage = .{ .input = 2, .output = 0, .cost = .{ .totalFromProvider = true } },
    });
    const current = try stored.append(.{
        .id = "",
        .parent_id = common,
        .role = "assistant",
        .content = "fictional sibling receipt",
        .provider = "fixture-vendor",
        .api = "fixture-api",
        .model = "active-only",
        .usage = .{ .input = 90, .output = 10, .cost = .{ .total = 5 } },
    });
    const other = try stored.append(.{
        .id = "",
        .parent_id = common,
        .role = "assistant",
        .content = "fictional estimated receipt",
        .provider = "fixture-vendor",
        .api = "fixture-api",
        .model = "a-second",
        .usage = .{ .input = 7, .output = 3, .cost = .{ .total = 0.25, .estimateSource = .local } },
    });
    const replay = try stored.append(.{
        .id = "",
        .parent_id = other,
        .kind = .replay,
        .role = "assistant",
        .content = "fictional replay",
        .provider = "fixture-vendor",
        .api = "fixture-api",
        .model = "projected-only",
    });
    const repeated = try stored.append(.{
        .id = "",
        .parent_id = replay,
        .role = "assistant",
        .content = "fictional duplicate model, separate receipt",
        .provider = "fixture-vendor",
        .api = "fixture-api",
        .model = "z-first",
        .usage = .{ .input = 4, .output = 1, .cost = .{ .totalFromProvider = true } },
    });
    const tool_row = try stored.append(.{
        .id = "",
        .parent_id = repeated,
        .role = "tool",
        .content = "fictional receipt without model identity",
        .usage = .{ .input = 1, .output = 0 },
    });
    const leaf = try stored.append(.{
        .id = "",
        .parent_id = tool_row,
        .role = "assistant",
        .content = "fictional unavailable usage",
        .provider = "fixture-vendor",
        .api = "fixture-api",
        .model = "usage-unknown",
    });
    try stored.setTip(current);
    stored.dirty = false;
    try t.expect(live.store.path == null);
    const before = try stored.toJsonl(a);
    defer a.free(before);
    const prior_numeric = try live.branchUsageEvidence(.{ .entry = leaf });

    var result = try live.branchModelStats(a, .{ .entry = leaf });
    defer result.deinit();
    try t.expectEqual(@as(usize, 4), result.groups.len);
    const zero = result.groups[0];
    try t.expectEqualStrings("z-first", zero.model.?);
    try t.expectEqualStrings("fixture-vendor", zero.provider.?);
    try t.expectEqualStrings("fixture-api", zero.api.?);
    try t.expect(zero.provider.?.ptr != stored.entry(common).?.provider.?.ptr);
    try t.expectEqual(@as(usize, 2), zero.byKind.assistant);
    try t.expectEqual(@as(u64, 6), zero.totals.tokens.input);
    try t.expectEqual(@as(u64, 1), zero.totals.tokens.output);
    try t.expectEqual(@as(usize, 2), zero.totals.providerBilledRecords);
    try t.expect(zero.totals.usageComplete);
    try t.expectEqual(.reported, zero.totals.costBasis);
    try t.expectEqual(@as(f64, 0), zero.totals.cost.float);

    const estimated = result.groups[1];
    try t.expectEqualStrings("a-second", estimated.model.?);
    try t.expectEqual(.estimated, estimated.totals.costBasis);
    try t.expectEqual(@as(f64, 0.25), estimated.totals.cost.float);

    const no_identity = result.groups[2];
    try t.expect(no_identity.provider == null and no_identity.api == null and no_identity.model == null);
    try t.expectEqual(@as(usize, 1), no_identity.byKind.toolResult);
    try t.expectEqual(@as(u64, 1), no_identity.totals.tokens.input);
    try t.expect(no_identity.totals.usageComplete and no_identity.totals.cost == .null);
    try t.expectEqual(.unknown, no_identity.totals.costBasis);

    const absent = result.groups[3];
    try t.expectEqualStrings("usage-unknown", absent.model.?);
    try t.expectEqual(@as(usize, 0), absent.totals.usageRecords);
    try t.expect(!absent.totals.usageComplete and absent.totals.cost == .null);
    try t.expectEqualDeep(prior_numeric, try live.branchUsageEvidence(.{ .entry = leaf }));

    var active = try live.branchModelStats(a, .{ .entry = current });
    defer active.deinit();
    try t.expectEqual(@as(usize, 2), active.groups.len);
    try t.expectEqualStrings("active-only", active.groups[1].model.?);
    var all = try live.modelStats(a);
    defer all.deinit();
    try t.expectEqual(@as(usize, 5), all.groups.len);
    var empty = try live.branchModelStats(a, .empty_root);
    defer empty.deinit();
    try t.expectEqual(@as(usize, 0), empty.groups.len);
    try t.expectError(error.UnknownEntry, live.branchModelStats(a, .{ .entry = "absent" }));
    {
        live.running = true;
        defer {
            live.running = false;
        }
        try t.expectError(error.AgentBusy, live.branchModelStats(a, .{ .entry = leaf }));
    }
    {
        const row = &stored.entries.items[stored.index.get(leaf).?];
        const old_parent = row.parent_id;
        defer {
            row.parent_id = old_parent;
        }
        row.parent_id = leaf;
        try t.expectError(error.InvalidSession, live.branchModelStats(a, .{ .entry = leaf }));
        try t.expectError(error.InvalidSession, live.branchUsageEvidence(.{ .entry = leaf }));
    }
    const after = try stored.toJsonl(a);
    defer a.free(after);
    try t.expectEqualStrings(before, after);
    try t.expectEqualStrings(current, live.state().active_leaf.?);
    try t.expect(!stored.dirty and live.store.path == null and mock.index == 0);

    for (stored.entries.items.len..usage_evidence.max_entries + 1) |_| {
        _ = try stored.appendMessage(null, "user", "", null, null);
    }
    try t.expectError(error.UsageEvidenceTooManyEntries, live.branchModelStats(a, .{ .entry = leaf }));
}

test "SDK recorded usage and model groups honor explicit empty roots at the physical ancestry bound" {
    const t = std.testing;
    const a = t.allocator;
    const limit = usage_evidence.max_entries;
    try t.expectEqual(@as(usize, 4096), limit);

    const EmptySelectionWitness = struct {
        fn verifyEmpty(recorded: SessionUsageEvidence) !void {
            try t.expectEqual(@as(usize, 0), recorded.eligible_entries);
            try t.expectEqual(@as(usize, 0), recorded.usage_entries);
            inline for (.{ "input", "output", "cache_read", "cache_write", "reasoning", "image_output", "cache_write_1h" }) |field| {
                const metric = @field(recorded, field);
                try t.expectEqualDeep(UsageEvidenceReading{ .source = .unavailable, .tokens = null }, metric.subtotal);
                try t.expectEqual(@as(usize, 0), metric.observed_entries);
                try t.expectEqual(@as(usize, 0), metric.ambiguous_zero_entries);
                try t.expectEqual(@as(usize, 0), metric.invalid_subset_entries);
                try t.expect(!metric.complete);
            }
        }

        fn verifyExplicitEmpty(owner: *const AgentSession) !void {
            try verifyEmpty(try owner.branchUsageEvidence(.empty_root));
            var groups = try owner.branchModelStats(a, .empty_root);
            defer groups.deinit();
            try t.expectEqual(@as(usize, 0), groups.groups.len);
        }

        fn verifyReceipt(recorded: SessionUsageEvidence) !void {
            try t.expectEqual(@as(usize, 1), recorded.eligible_entries);
            try t.expectEqual(@as(usize, 1), recorded.usage_entries);
            try t.expectEqualDeep(UsageEvidenceReading{ .source = .observed, .tokens = 2 }, recorded.input.subtotal);
            try t.expectEqualDeep(UsageEvidenceReading{ .source = .observed, .tokens = 3 }, recorded.output.subtotal);
            try t.expect(recorded.input.complete and recorded.output.complete);
        }

        fn verifyNonempty(owner: *const AgentSession, entry_id: []const u8, within_limit: bool) !void {
            const selected: UsageBranchAnchor = .{ .entry = entry_id };
            if (!within_limit) {
                try t.expectError(error.UsageEvidenceTooManyEntries, owner.branchUsageEvidence(selected));
                try t.expectError(error.UsageEvidenceTooManyEntries, owner.branchModelStats(a, selected));
                return;
            }
            try verifyReceipt(try owner.branchUsageEvidence(selected));
            var groups = try owner.branchModelStats(a, selected);
            defer groups.deinit();
            try t.expectEqual(@as(usize, 1), groups.groups.len);
            try t.expectEqualStrings("fictional-model", groups.groups[0].model.?);
            try t.expect(groups.groups[0].totals.usageComplete);
            try t.expectEqual(@as(usize, 1), groups.groups[0].totals.usageRecords);
            try t.expectEqual(@as(u64, 2), groups.groups[0].totals.tokens.input);
            try t.expectEqual(@as(u64, 3), groups.groups[0].totals.tokens.output);
        }

        fn verifyActiveAndWhole(owner: *const AgentSession, within_limit: bool) !void {
            if (within_limit) {
                try verifyReceipt(try owner.activeUsageEvidence());
                try verifyReceipt(try owner.usageEvidence());
            } else {
                try t.expectError(error.UsageEvidenceTooManyEntries, owner.activeUsageEvidence());
                try t.expectError(error.UsageEvidenceTooManyEntries, owner.usageEvidence());
            }
        }

        fn verifyRefusals(owner: *AgentSession) !void {
            for ([_][]const u8{ "", "missing-fictional-usage-id" }) |unknown| {
                try t.expectError(error.UnknownEntry, owner.branchUsageEvidence(.{ .entry = unknown }));
                try t.expectError(error.UnknownEntry, owner.branchModelStats(a, .{ .entry = unknown }));
            }
            owner.running = true;
            defer owner.running = false;
            try t.expectError(error.AgentBusy, owner.activeUsageEvidence());
            try t.expectError(error.AgentBusy, owner.branchUsageEvidence(.empty_root));
            try t.expectError(error.AgentBusy, owner.branchModelStats(a, .empty_root));
            try t.expectError(error.AgentBusy, owner.branchUsageEvidence(.{ .entry = "missing-fictional-usage-id" }));
            try t.expectError(error.AgentBusy, owner.branchModelStats(a, .{ .entry = "missing-fictional-usage-id" }));
        }
    };

    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "empty-usage-bound-fixture" });
    defer live.deinit();
    const stored = &live.store.session;
    const first = try stored.append(.{
        .id = "",
        .parent_id = null,
        .role = "assistant",
        .content = "fictional recorded receipt",
        .provider = "fictional-provider",
        .api = "fictional-api",
        .model = "fictional-model",
        .usage = .{ .input = 2, .output = 3 },
    });
    var tip = first;
    for (2..(limit + 2)) |length| {
        tip = try stored.appendMessage(tip, "user", "fictional inactive row", null, null);
        if (length < limit) continue;
        const within_limit = length == limit;
        const sequence = stored.next_seq;
        const original = try live.originalActiveUsageEvidence();
        const before = try stored.toJsonl(a);
        defer a.free(before);

        try EmptySelectionWitness.verifyActiveAndWhole(&live, within_limit);
        try EmptySelectionWitness.verifyNonempty(&live, tip, within_limit);
        // Even a one-row selected ancestry retains the existing physical
        // cap when its explicitly selected starting ID is non-null.
        try EmptySelectionWitness.verifyNonempty(&live, first, within_limit);
        try EmptySelectionWitness.verifyExplicitEmpty(&live);
        try EmptySelectionWitness.verifyRefusals(&live);
        try t.expectEqualStrings(tip, live.state().active_leaf.?);

        try t.expect(try live.selectEmptyRootAtCheckpoint(try live.checkpointActiveHistory()));
        try t.expect(live.state().active_leaf == null);
        try EmptySelectionWitness.verifyEmpty(try live.activeUsageEvidence());
        try EmptySelectionWitness.verifyExplicitEmpty(&live);
        try EmptySelectionWitness.verifyNonempty(&live, tip, within_limit);
        try EmptySelectionWitness.verifyNonempty(&live, first, within_limit);
        try EmptySelectionWitness.verifyRefusals(&live);
        if (within_limit) {
            try EmptySelectionWitness.verifyReceipt(try live.usageEvidence());
        } else {
            try t.expectError(error.UsageEvidenceTooManyEntries, live.usageEvidence());
        }
        try t.expectEqual(length, try live.getEntryCount());
        try t.expectEqual(sequence, stored.next_seq);

        try live.selectLeaf(tip);
        try t.expectEqualStrings(tip, live.state().active_leaf.?);
        try EmptySelectionWitness.verifyActiveAndWhole(&live, within_limit);
        try EmptySelectionWitness.verifyExplicitEmpty(&live);
        try t.expectEqualDeep(original, try live.originalActiveUsageEvidence());
        try t.expectEqual(length, try live.getEntryCount());
        try t.expectEqual(sequence, stored.next_seq);
        try t.expectEqualStrings(first, stored.entries.items[0].id);
        try t.expectEqualStrings(tip, stored.entries.items[length - 1].id);
        const after = try stored.toJsonl(a);
        defer a.free(after);
        try t.expectEqualStrings(before, after);
    }
    try t.expect(mock.index == 0 and live.store.path == null);
}

test "SDK model context budgets are explicit, bounded, and not sticky" {
    const t = std.testing;
    const a = t.allocator;
    var left = try ai.mock.MockModel.loadFromJson(a, "[{\"content\":\"unused left reply\"}]");
    defer left.deinit(a);
    var right = try ai.mock.MockModel.loadFromJson(a, "[{\"content\":\"unused right reply\"}]");
    defer right.deinit(a);
    var session = try createAgentSession(a, t.io, .{
        .client = left.client(),
        .provider = "local",
        .api = "mock",
        .model = "original",
        .compaction = .{ .context_window = 8000, .reserve_tokens = 200, .keep_recent_tokens = 400 },
        .tools = &.{.read},
    });
    defer session.deinit();
    const bounded: Model = .{
        .client = right.client(),
        .provider = "local",
        .api = "mock",
        .model = "bounded",
        .model_window = 4096,
        .context_budget = .{ .reserve_tokens = 600 },
    };
    const plain: Model = .{ .client = left.client(), .provider = "local", .api = "mock", .model = "plain" };
    try session.setScopedModels(&.{ bounded, plain });
    try t.expectEqualStrings("bounded", (try session.cycleModel(.next)).?.model);
    const policy = try session.contextUsage();
    try t.expectEqual(4096, policy.contextWindow.?);
    try t.expectEqual(600, policy.reserveTokens);
    try t.expectEqual(400, policy.keepRecentTokens);
    try t.expect(!session.state().auto_compact);
    var forbidden = plain;
    forbidden.thinking_level = "high";
    forbidden.context_budget.keep_recent_tokens = 0;
    try t.expectError(error.InvalidModelContextBudget, session.setModel(forbidden));
    try t.expectError(error.InvalidModelContextBudget, session.setScopedModels(&.{forbidden}));
    forbidden.context_budget = .{ .reserve_tokens = 1_000_000_001 };
    try t.expectError(error.InvalidModelContextBudget, session.setModel(forbidden));
    try t.expectEqualStrings("off", session.state().thinking_level);
    try t.expectEqualStrings("bounded", session.currentModel().?.model);
    try t.expectEqual(600, (try session.contextUsage()).reserveTokens);
    try t.expectEqualStrings("plain", (try session.cycleModel(.next)).?.model);
    const reset = try session.contextUsage();
    try t.expectEqual(8000, reset.contextWindow.?);
    try t.expectEqual(200, reset.reserveTokens);
    try t.expectEqual(400, reset.keepRecentTokens);
    try t.expect(session.getGrantedTools().contains(.read));
    try t.expectEqual(0, try session.getEntryCount());
    try t.expectEqual(0, left.index + right.index);
}

const NativeLifecycleFixture = struct {
    sequence: [4]@FieldType(NativeLifecycleEvent, "kind") = undefined,
    count: usize = 0,
    exact: bool = true,

    const manifest = "{\"id\":\"owned.fixture\",\"version\":1,\"capability\":\"lifecycle\"}";

    fn record(ctx: ?*anyopaque, value: NativeLifecycleEvent) void {
        const self: *NativeLifecycleFixture = @ptrCast(@alignCast(ctx.?));
        if (self.count >= self.sequence.len or !std.mem.eql(u8, value.extension_id, "owned.fixture")) {
            self.exact = false;
            return;
        }
        self.sequence[self.count] = value.kind;
        self.count += 1;
    }

    fn noModel(_: *anyopaque, _: Allocator, _: []const ai.ChatMessage, _: []const u8) anyerror!ai.ModelResponse {
        return error.UnexpectedModelCall;
    }

    fn options(self: *NativeLifecycleFixture, id: []const u8, data: []const u8) Options {
        return .{
            .client = .{ .ptr = self, .completeFn = noModel },
            .native_extension = .{ .id = id, .manifest = data, .context = self, .receive = record },
        };
    }
};

test "explicit native SDK lifecycle fires once per phase and owns its identity" {
    const t = std.testing;
    var fixture: NativeLifecycleFixture = .{};
    var id = "owned.fixture".*;
    var manifest = NativeLifecycleFixture.manifest.*;
    {
        var session = try createAgentSession(t.allocator, t.io, fixture.options(&id, &manifest));
        defer session.deinit();
        @memset(&id, 0);
        @memset(&manifest, 0);
        try t.expectEqual(@as(usize, 1), fixture.count);
        try t.expectEqual(.session_start, fixture.sequence[0]);
        try t.expect(try session.detachNativeExtension());
        try t.expect(!(try session.detachNativeExtension()));
        try t.expectEqual(@as(usize, 2), fixture.count);
        try t.expectEqual(.shutdown, fixture.sequence[1]);
    }
    try t.expect(fixture.exact);
    try t.expectEqual(@as(usize, 2), fixture.count);
}

test "SDK native shutdown fences detach and teardown without activating the queue" {
    const t = std.testing;
    const a = t.allocator;
    const NativeShutdownFenceWitness = struct {
        owner: ?*AgentSession = null,
        starts: usize = 0,
        shutdowns: usize = 0,
        requests: usize = 0,
        identity_intact: bool = true,
        fenced: bool = false,
        rename_refused: bool = false,
        prompt_refused: bool = false,
        queue_intact: bool = false,

        fn complete(raw: *anyopaque, _: Allocator, _: []const ai.ChatMessage, _: []const u8) anyerror!ai.ModelResponse {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.requests += 1;
            return error.UnexpectedShutdownModelCall;
        }

        fn receive(raw: ?*anyopaque, event: NativeLifecycleEvent) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.identity_intact = self.identity_intact and std.mem.eql(u8, event.extension_id, "detach-fence.fixture");
            switch (event.kind) {
                .session_start => {
                    self.starts += 1;
                    return;
                },
                .shutdown => self.shutdowns += 1,
            }
            const owner = self.owner orelse return;
            self.fenced = owner.state().running and owner.native_extension == null and !owner.queue.busy();
            const inventory = owner.inspectPendingQueue(null);
            self.rename_refused = if (owner.setSessionName("not during shutdown")) |_| false else |err| err == error.AgentBusy;
            var nested = owner.promptInputWithOutcome(.{ .text = "fictional nested prompt" }, null);
            defer nested.deinit(owner.gpa);
            self.prompt_refused = switch (nested) {
                .not_started => |err| err == error.AgentBusy,
                else => false,
            };
            self.queue_intact = owner.pending() == 1 and !owner.queue.busy() and
                std.meta.eql(inventory, owner.inspectPendingQueue(null));
        }
    };

    for ([_]bool{ true, false }) |manual| {
        var probe: NativeShutdownFenceWitness = .{};
        {
            var owner = try createAgentSession(a, t.io, .{
                .id = "native-shutdown-fixture",
                .client = .{ .ptr = &probe, .completeFn = NativeShutdownFenceWitness.complete },
                .stream = false,
                .native_extension = .{
                    .id = "detach-fence.fixture",
                    .manifest = "{\"id\":\"detach-fence.fixture\",\"version\":1,\"capability\":\"lifecycle\"}",
                    .context = &probe,
                    .receive = NativeShutdownFenceWitness.receive,
                },
            });
            defer owner.deinit();
            probe.owner = &owner;
            try owner.setSessionName("before shutdown");
            try owner.queue.push(.followUp, "existing fictional draft", false);
            const inventory = owner.inspectPendingQueue(null);
            try t.expectEqual(@as(usize, 1), probe.starts);
            try t.expectEqual(@as(usize, 0), probe.shutdowns);

            if (manual) {
                try t.expect(try owner.detachNativeExtension());
                try t.expect(!(try owner.detachNativeExtension()));
                try t.expectEqual(@as(usize, 1), probe.shutdowns);
                try t.expect(!owner.state().running and owner.state().session_file == null);
                try t.expectEqualStrings("before shutdown", owner.state().session_name.?);
                try t.expectEqualDeep(inventory, owner.inspectPendingQueue(null));
                var pending_drafts = try owner.getQueue(a);
                defer pending_drafts.deinit();
                try t.expectEqual(@as(usize, 1), pending_drafts.follow_up.len);
                try t.expectEqualStrings("existing fictional draft", pending_drafts.follow_up[0]);
                var detached = try owner.getNativeExtensionCommands(a);
                defer detached.deinit();
                try t.expect(detached.rows.len == 0 and detached.source_info == null);
                try owner.setSessionName("after shutdown");
                try t.expectEqualStrings("after shutdown", owner.state().session_name.?);
            }
        }
        probe.owner = null;
        try t.expectEqual(@as(usize, 1), probe.starts);
        try t.expectEqual(@as(usize, 1), probe.shutdowns);
        try t.expectEqual(@as(usize, 0), probe.requests);
        try t.expect(probe.identity_intact and probe.fenced and probe.rename_refused and probe.prompt_refused and probe.queue_intact);
    }
}

test "SDK native command metadata owns raw registrations and disappears on detach" {
    const t = std.testing;
    const a = t.allocator;
    const NativeCommandFixtureLifecycle = struct {
        starts: usize = 0,
        stops: usize = 0,
        id_intact: bool = true,

        fn receive(raw: ?*anyopaque, event: NativeLifecycleEvent) void {
            const fixture: *@This() = @ptrCast(@alignCast(raw.?));
            fixture.id_intact = fixture.id_intact and std.mem.eql(u8, "native-commands-fixture", event.extension_id);
            switch (event.kind) {
                .session_start => fixture.starts += 1,
                .shutdown => fixture.stops += 1,
            }
        }
    };
    const NativeCommandCaptureFaults = struct {
        fn capture(allocator: Allocator, owner: *const AgentSession) !void {
            var snapshot = try owner.getNativeExtensionCommands(allocator);
            defer snapshot.deinit();
            try t.expectEqual(@as(usize, 3), snapshot.rows.len);
            try t.expect(snapshot.source_info != null);
        }
    };

    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var lifecycle: NativeCommandFixtureLifecycle = .{};
    var caller_id = "native-commands-fixture".*;
    var caller_name = "alpha".*;
    var repeated_name = "alpha".*;
    var caller_description = "last declaration".*;
    var declarations = [_]NativeCommandDescriptor{
        .{ .name = &caller_name, .description = "first declaration" },
        .{ .name = "Raw:2" },
        .{ .name = &repeated_name, .description = &caller_description },
        .{ .name = "Alpha", .description = "" },
    };
    try t.expect(declarations[0].name.ptr != declarations[2].name.ptr);
    const extension: NativeExtension = .{
        .id = &caller_id,
        .context = &lifecycle,
        .manifest = "{\"version\":1,\"id\":\"native-commands-fixture\",\"capability\":\"lifecycle\"}",
        .receive = NativeCommandFixtureLifecycle.receive,
        .commands = &declarations,
    };
    var wrong = extension;
    wrong.id = "wrong-lease";
    try t.expectError(error.NativeExtensionNotAuthorized, createAgentSession(a, t.io, .{ .client = mock.client(), .native_extension = wrong }));
    wrong = extension;
    wrong.manifest = "{\"version\":1,\"id\":\"native-commands-fixture\",\"capability\":\"lifecycle\",\"commands\":[]}";
    try t.expectError(error.InvalidNativeExtensionManifest, createAgentSession(a, t.io, .{ .client = mock.client(), .native_extension = wrong }));

    const long_name = [_]u8{'x'} ** 65;
    for ([_][]const u8{ "", "/wrong", "with space", "bad\tname", &long_name }) |bad_name| {
        const invalid = [_]NativeCommandDescriptor{.{ .name = bad_name }};
        wrong = extension;
        wrong.commands = &invalid;
        try t.expectError(error.InvalidNativeCommandName, createAgentSession(a, t.io, .{ .client = mock.client(), .native_extension = wrong }));
    }
    const too_many = [_]NativeCommandDescriptor{.{ .name = "same" }} ** 33;
    wrong = extension;
    wrong.commands = &too_many;
    try t.expectError(error.NativeCommandDeclarationLimit, createAgentSession(a, t.io, .{ .client = mock.client(), .native_extension = wrong }));
    const long_description = [_]u8{'x'} ** 257;
    for ([_][]const u8{ &long_description, "bad\x1bdescription" }) |bad_description| {
        const malformed = [_]NativeCommandDescriptor{.{ .name = "valid", .description = bad_description }};
        wrong.commands = &malformed;
        try t.expectError(error.InvalidNativeCommandDescription, createAgentSession(a, t.io, .{ .client = mock.client(), .native_extension = wrong }));
    }
    try t.expectEqual(@as(usize, 0), lifecycle.starts);
    try t.expectEqual(@as(usize, 0), lifecycle.stops);

    var no_storage = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    {
        var blank_lifecycle: NativeCommandFixtureLifecycle = .{};
        var blank_extension = extension;
        blank_extension.context = &blank_lifecycle;
        blank_extension.commands = &.{};
        var blank_owner = try createAgentSession(a, t.io, .{ .client = mock.client(), .native_extension = blank_extension });
        defer blank_owner.deinit();
        var blank_view = try blank_owner.getNativeExtensionCommands(no_storage.allocator());
        defer blank_view.deinit();
        try t.expect(blank_view.rows.len == 0 and blank_view.source_info == null);
        try t.expectEqual(@as(usize, 1), blank_lifecycle.starts);
    }
    var retained_commands: NativeCommandSnapshot = .{};
    defer retained_commands.deinit();
    {
        var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .native_extension = extension });
        defer live.deinit();
        try t.expectEqual(@as(usize, 1), lifecycle.starts);

        @memset(caller_id[0..], 'x');
        @memset(caller_name[0..], 'x');
        @memset(repeated_name[0..], 'x');
        @memset(caller_description[0..], 'x');
        declarations[1] = .{ .name = "not the originally registered row" };
        {
            live.running = true;
            defer live.running = false;
            try t.expectError(error.AgentBusy, live.getNativeExtensionCommands(no_storage.allocator()));
        }
        const live_owner: *const AgentSession = &live;
        try t.checkAllAllocationFailures(a, NativeCommandCaptureFaults.capture, .{live_owner});
        retained_commands = try live.getNativeExtensionCommands(a);
        try t.expect(try live.detachNativeExtension());
        try t.expect(!try live.detachNativeExtension());
        var detached_view = try live.getNativeExtensionCommands(no_storage.allocator());
        defer detached_view.deinit();
        try t.expect(detached_view.rows.len == 0 and detached_view.source_info == null);
        try t.expect(live.store.path == null);
    }
    try t.expect(!no_storage.has_induced_failure);
    try t.expect(lifecycle.id_intact);
    try t.expectEqual(@as(usize, 1), lifecycle.starts);
    try t.expectEqual(@as(usize, 1), lifecycle.stops);
    try t.expectEqual(@as(usize, 0), mock.index);

    try t.expectEqual(@as(usize, 3), retained_commands.rows.len);
    try t.expectEqualStrings("alpha", retained_commands.rows[0].name);
    try t.expectEqualStrings("last declaration", retained_commands.rows[0].description.?);
    try t.expectEqualStrings("Raw:2", retained_commands.rows[1].name);
    try t.expect(retained_commands.rows[1].description == null);
    try t.expectEqualStrings("Alpha", retained_commands.rows[2].name);
    try t.expectEqualStrings("", retained_commands.rows[2].description.?);
    const provenance = retained_commands.source_info orelse return error.MissingNativeCommandSource;
    try t.expectEqualStrings("native-commands-fixture", provenance.extension_id);
    try t.expectEqualStrings("<native:native-commands-fixture>", provenance.path);
    try t.expectEqualStrings("native", NativeCommandSourceInfo.source);
    try t.expectEqualStrings("temporary", NativeCommandSourceInfo.scope);
    try t.expectEqualStrings("top-level", NativeCommandSourceInfo.origin);
}

test "SDK lifecycle handoff retains inert command metadata and refuses callback reads" {
    const t = std.testing;
    const a = t.allocator;
    const Tape = struct {
        const Self = @This();
        const Owner = enum { previous, replacement };
        const Mark = struct {
            owner: Owner,
            phase: @FieldType(NativeLifecycleEvent, "kind"),
        };
        marks: [4]Mark = undefined,
        count: usize = 0,
        exact: bool = true,

        const Receiver = struct {
            side: Owner,
            tape: *Self,
            refused_allocator: Allocator,
            during_handoff: ?*const AgentSession = null,
            attempted: usize = 0,
            busy_reads: usize = 0,

            fn receive(raw: ?*anyopaque, event: NativeLifecycleEvent) void {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                if (self.tape.count == self.tape.marks.len or !std.mem.eql(u8, event.extension_id, "metadata-handoff.fixture")) {
                    self.tape.exact = false;
                    return;
                }
                self.tape.marks[self.tape.count] = .{ .owner = self.side, .phase = event.kind };
                self.tape.count += 1;
                // Only the two real handoff callbacks may probe the same
                // live owner. The constructor and detach only record phases.
                const live = self.during_handoff orelse return;
                self.attempted += 1;
                if (live.getNativeExtensionCommands(self.refused_allocator)) |unexpected| {
                    var snapshot = unexpected;
                    snapshot.deinit();
                } else |err| {
                    if (err == error.AgentBusy) self.busy_reads += 1;
                }
            }
        };

        fn expectMetadata(snapshot: *const NativeCommandSnapshot) !void {
            try t.expectEqual(@as(usize, 2), snapshot.rows.len);
            try t.expectEqualStrings("alpha.fixture", snapshot.rows[0].name);
            try t.expectEqualStrings("First owned description", snapshot.rows[0].description orelse return error.MissingFixtureDescription);
            try t.expectEqualStrings("beta.fixture", snapshot.rows[1].name);
            try t.expect(snapshot.rows[1].description == null);
            const provenance = snapshot.source_info orelse return error.MissingFixtureProvenance;
            try t.expectEqualStrings("metadata-handoff.fixture", provenance.extension_id);
            try t.expectEqualStrings("<native:metadata-handoff.fixture>", provenance.path);
        }
    };

    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var refuse_allocation = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    var tape: Tape = .{};
    var previous: Tape.Receiver = .{ .side = .previous, .tape = &tape, .refused_allocator = refuse_allocation.allocator() };
    var replacement: Tape.Receiver = .{ .side = .replacement, .tape = &tape, .refused_allocator = refuse_allocation.allocator() };
    var old_snapshot: NativeCommandSnapshot = .{};
    defer old_snapshot.deinit();
    var new_snapshot: NativeCommandSnapshot = .{};
    defer new_snapshot.deinit();

    {
        var original_name = "alpha.fixture".*;
        var original_description = "First owned description".*;
        const declarations = [_]NativeCommandDescriptor{
            .{ .name = &original_name, .description = &original_description },
            .{ .name = "beta.fixture" },
        };
        var live = try createAgentSession(a, t.io, .{
            .client = mock.client(),
            .id = "owned-metadata-handoff",
            .native_extension = .{
                .id = "metadata-handoff.fixture",
                .manifest = "{\"id\":\"metadata-handoff.fixture\",\"version\":1,\"capability\":\"lifecycle\"}",
                .context = &previous,
                .receive = Tape.Receiver.receive,
                .commands = &declarations,
            },
        });
        defer live.deinit();

        try t.expectEqual(@as(usize, 1), tape.count);
        @memset(original_name[0..], 'x');
        @memset(original_description[0..], 'x');
        old_snapshot = try live.getNativeExtensionCommands(a);
        try Tape.expectMetadata(&old_snapshot);

        const registered_rows = (live.native_extension orelse return error.MissingFixtureLease).commands;
        previous.during_handoff = &live;
        replacement.during_handoff = &live;
        {
            defer {
                previous.during_handoff = null;
                replacement.during_handoff = null;
            }
            try t.expect(try live.handoffNativeExtensionContext(&previous, &replacement));
        }
        try t.expectEqual(@as(usize, 3), tape.count);
        try t.expectEqual(@as(usize, 1), previous.attempted);
        try t.expectEqual(@as(usize, 1), previous.busy_reads);
        try t.expectEqual(@as(usize, 1), replacement.attempted);
        try t.expectEqual(@as(usize, 1), replacement.busy_reads);
        try t.expect(!refuse_allocation.has_induced_failure);

        const live_lease = live.native_extension orelse return error.MissingFixtureLease;
        try t.expect(live_lease.context == @as(?*anyopaque, &replacement));
        try t.expect(live_lease.commands.ptr == registered_rows.ptr);
        new_snapshot = try live.getNativeExtensionCommands(a);
        try Tape.expectMetadata(&new_snapshot);
        try t.expect(old_snapshot.rows.ptr != new_snapshot.rows.ptr);

        try t.expect(try live.detachNativeExtension());
        try t.expect(!try live.detachNativeExtension());
        var detached = try live.getNativeExtensionCommands(refuse_allocation.allocator());
        defer detached.deinit();
        try t.expect(detached.rows.len == 0 and detached.source_info == null and detached.memory == null);
        try t.expect(!refuse_allocation.has_induced_failure);
        try t.expect(live.store.path == null and live.pending() == 0 and mock.index == 0);
    }

    try t.expect(tape.exact);
    try t.expectEqual(@as(usize, 4), tape.count);
    try t.expectEqualDeep([_]Tape.Mark{
        .{ .owner = .previous, .phase = .session_start },
        .{ .owner = .previous, .phase = .shutdown },
        .{ .owner = .replacement, .phase = .session_start },
        .{ .owner = .replacement, .phase = .shutdown },
    }, tape.marks);
    try Tape.expectMetadata(&old_snapshot);
    try Tape.expectMetadata(&new_snapshot);
}

test "native SDK manifests are inert bounded data and rejected before lifecycle" {
    const t = std.testing;
    var fixture: NativeLifecycleFixture = .{};
    for ([_]struct { []const u8, anyerror }{
        .{ "{\"id\":\"another\",\"version\":1,\"capability\":\"lifecycle\"}", error.NativeExtensionNotAuthorized },
        .{ "{\"id\":\"owned.fixture\",\"version\":1,\"capability\":\"tools\"}", error.NativeExtensionNotAuthorized },
        .{ "{\"id\":\"owned.fixture\",\"version\":2,\"capability\":\"lifecycle\"}", error.InvalidNativeExtensionManifest },
        .{ "{\"id\":\"owned.fixture\",\"version\":1,\"capability\":\"lifecycle\",\"load\":\"outside\"}", error.InvalidNativeExtensionManifest },
        .{ "{\"id\":\"owned.fixture\",\"version\":1,\"capability\":\"lifecycle\",\"capability\":\"lifecycle\"}", error.InvalidNativeExtensionManifest },
        .{ " " ** 4097, error.InvalidNativeExtensionManifest },
    }) |item| try t.expectError(item[1], createAgentSession(t.allocator, t.io, fixture.options("owned.fixture", item[0])));
    try t.expectEqual(@as(usize, 0), fixture.count);
    var defaults = fixture.options("owned.fixture", NativeLifecycleFixture.manifest);
    defaults.native_extension = null;
    var muted = try createAgentSession(t.allocator, t.io, defaults);
    muted.deinit();
    try t.expectEqual(@as(usize, 0), fixture.count);
}

test "SDK native lifecycle hands off one admitted context with guarded shutdown and start" {
    const t = std.testing;
    const a = t.allocator;
    const HandoffTape = struct {
        const Tape = @This();
        const Owner = enum { previous, replacement };
        const Mark = struct {
            owner: Owner,
            phase: @FieldType(NativeLifecycleEvent, "kind"),
        };
        marks: [4]Mark = undefined,
        count: usize = 0,
        exact: bool = true,

        const Receiver = struct {
            owner: Owner,
            tape: *Tape,
            during_handoff: ?*AgentSession = null,
            checked: usize = 0,
            refused: bool = false,

            fn busy(result: anyerror!bool) bool {
                return if (result) |_| false else |err| err == error.AgentBusy;
            }

            fn receive(raw: ?*anyopaque, event: NativeLifecycleEvent) void {
                const self: *@This() = @ptrCast(@alignCast(raw.?));
                if (self.tape.count == self.tape.marks.len or
                    !std.mem.eql(u8, event.extension_id, "lease.fixture"))
                {
                    self.tape.exact = false;
                    return;
                }
                self.tape.marks[self.tape.count] = .{ .owner = self.owner, .phase = event.kind };
                self.tape.count += 1;
                const live = self.during_handoff orelse return;
                self.checked += 1;
                const detach_blocked = busy(live.detachNativeExtension());
                const handoff_blocked = busy(live.handoffNativeExtensionContext(self, null));
                const enqueue_blocked = if (live.steer("unadmitted fixture draft")) |_|
                    false
                else |err|
                    err == error.TurnAlreadyFinished;
                var prompt = live.promptInputWithOutcome(.{ .text = "must not enter" }, null);
                defer prompt.deinit(live.gpa);
                const turn_blocked = switch (prompt) {
                    .not_started => |err| err == error.AgentBusy,
                    else => false,
                };
                self.refused = detach_blocked and handoff_blocked and enqueue_blocked and turn_blocked;
            }
        };
    };

    var tape: HandoffTape = .{};
    var previous: HandoffTape.Receiver = .{ .owner = .previous, .tape = &tape };
    var replacement: HandoffTape.Receiver = .{ .owner = .replacement, .tape = &tape };
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var failures = t.FailingAllocator.init(a, .{});
    var live = try createAgentSession(failures.allocator(), t.io, .{
        .client = mock.client(),
        .id = "same-lifecycle-owner",
        .native_extension = .{
            .id = "lease.fixture",
            .manifest = "{\"id\":\"lease.fixture\",\"version\":1,\"capability\":\"lifecycle\"}",
            .context = &previous,
            .receive = HandoffTape.Receiver.receive,
        },
    });
    defer live.deinit();

    const existing_id = live.native_extension.?.id.ptr;
    try t.expectEqual(@as(usize, 1), tape.count);
    try t.expectError(error.StaleNativeExtensionContext, live.handoffNativeExtensionContext(&replacement, null));
    try t.expect(!(try live.handoffNativeExtensionContext(&previous, &previous)));
    {
        live.running = true;
        defer live.running = false;
        try t.expectError(error.AgentBusy, live.handoffNativeExtensionContext(&previous, &replacement));
    }
    {
        live.queue.begin(0);
        defer live.queue.finish();
        try t.expectError(error.AgentBusy, live.handoffNativeExtensionContext(&previous, &replacement));
    }
    try live.queue.push(.followUp, "fictional retained draft", false);
    const pending = live.inspectPendingQueue(null).?;
    try t.expectError(error.PendingMessages, live.handoffNativeExtensionContext(&previous, &replacement));
    try t.expectEqualDeep(pending, live.inspectPendingQueue(null).?);
    try t.expectEqual(@as(usize, 1), tape.count);
    try live.clearQueue();
    const empty = live.inspectPendingQueue(null).?;

    previous.during_handoff = &live;
    replacement.during_handoff = &live;
    {
        const reset_fail_index = failures.fail_index;
        failures.fail_index = failures.alloc_index;
        defer failures.fail_index = reset_fail_index;
        try t.expect(try live.handoffNativeExtensionContext(&previous, &replacement));
    }
    previous.during_handoff = null;
    replacement.during_handoff = null;

    try t.expectEqual(@as(usize, 1), previous.checked);
    try t.expectEqual(@as(usize, 1), replacement.checked);
    try t.expect(previous.refused and replacement.refused);
    try t.expect(live.native_extension.?.id.ptr == existing_id);
    try t.expect(live.native_extension.?.context == @as(?*anyopaque, &replacement));
    try t.expectEqualDeep(empty, live.inspectPendingQueue(null).?);
    try t.expect(!live.running and !live.queue.busy());

    try t.expect(try live.detachNativeExtension());
    try t.expect(!(try live.detachNativeExtension()));
    try t.expectError(error.NoNativeExtension, live.handoffNativeExtensionContext(&replacement, &previous));
    try t.expect(tape.exact);
    try t.expectEqual(@as(usize, 4), tape.count);
    try t.expectEqualDeep([_]HandoffTape.Mark{
        .{ .owner = .previous, .phase = .session_start },
        .{ .owner = .previous, .phase = .shutdown },
        .{ .owner = .replacement, .phase = .session_start },
        .{ .owner = .replacement, .phase = .shutdown },
    }, tape.marks);
    try t.expect(mock.index == 0 and live.store.path == null);
}

test "SDK native context handoff refuses every admitted non-lifecycle interest without changing its owner" {
    const t = std.testing;
    const a = t.allocator;
    const ExtraInterest = enum { prompt_outcome, prompt_activity, session_transition, read_execution, session_preflight };
    const HandoffInterestWitness = struct {
        starts: usize = 0,
        stops: usize = 0,
        other_calls: usize = 0,

        fn lifecycle(raw: ?*anyopaque, event: NativeLifecycleEvent) void {
            const witness: *@This() = @ptrCast(@alignCast(raw.?));
            switch (event.kind) {
                .session_start => witness.starts += 1,
                .shutdown => witness.stops += 1,
            }
        }

        fn promptOutcome(raw: ?*anyopaque, _: NativePromptOutcome) void {
            countOther(raw);
        }

        fn promptActivity(raw: ?*anyopaque, _: NativePromptActivity) void {
            countOther(raw);
        }

        fn sessionTransition(raw: ?*anyopaque, _: NativeSessionChange) void {
            countOther(raw);
        }

        fn readExecution(raw: ?*anyopaque, _: NativeReadExecution) void {
            countOther(raw);
        }

        fn preflight(raw: ?*anyopaque, _: NativeSessionOperation) NativeSessionDecision {
            countOther(raw);
            return .permit;
        }

        fn countOther(raw: ?*anyopaque) void {
            const witness: *@This() = @ptrCast(@alignCast(raw.?));
            witness.other_calls += 1;
        }
    };
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);

    for ([_]ExtraInterest{ .prompt_outcome, .prompt_activity, .session_transition, .read_execution, .session_preflight }) |interest| {
        const manifest: []const u8 = switch (interest) {
            .prompt_outcome => "{\"id\":\"handoff-extra.fixture\",\"version\":1,\"capability\":\"lifecycle-prompt-outcomes\"}",
            .prompt_activity => "{\"id\":\"handoff-extra.fixture\",\"version\":1,\"capability\":\"lifecycle-prompt-activity\"}",
            .session_transition => "{\"id\":\"handoff-extra.fixture\",\"version\":2,\"capabilities\":[\"lifecycle\",\"session-transitions\"]}",
            .read_execution => "{\"id\":\"handoff-extra.fixture\",\"version\":2,\"capabilities\":[\"lifecycle\",\"read-execution\"]}",
            .session_preflight => "{\"id\":\"handoff-extra.fixture\",\"version\":2,\"capabilities\":[\"lifecycle\",\"session-preflight\"]}",
        };
        var previous: HandoffInterestWitness = .{};
        var replacement: HandoffInterestWitness = .{};
        var live = try createAgentSession(a, t.io, .{
            .client = mock.client(),
            .id = "same-extra-interest-owner",
            .native_extension = .{
                .id = "handoff-extra.fixture",
                .manifest = manifest,
                .context = &previous,
                .receive = HandoffInterestWitness.lifecycle,
                .observe_prompt = if (interest == .prompt_outcome or interest == .prompt_activity) HandoffInterestWitness.promptOutcome else null,
                .observe_activity = if (interest == .prompt_activity) HandoffInterestWitness.promptActivity else null,
                .observe_session = if (interest == .session_transition) HandoffInterestWitness.sessionTransition else null,
                .observe_read_execution = if (interest == .read_execution) HandoffInterestWitness.readExecution else null,
                .before_session_transition = if (interest == .session_preflight) HandoffInterestWitness.preflight else null,
            },
        });
        defer live.deinit();

        const initial = live.native_extension.?;
        const pending = live.inspectPendingQueue(null).?;
        try t.expectEqualDeep(HandoffInterestWitness{ .starts = 1 }, previous);
        try t.expectError(error.NativeExtensionHandoffRequiresLifecycleOnly, live.handoffNativeExtensionContext(&previous, &replacement));
        try t.expectError(error.NativeExtensionHandoffRequiresLifecycleOnly, live.handoffNativeExtensionContext(&previous, &previous));
        const unchanged = live.native_extension.?;
        try t.expect(unchanged.context == @as(?*anyopaque, &previous) and unchanged.id.ptr == initial.id.ptr);
        try t.expect(unchanged.receive == initial.receive and unchanged.observe_prompt == initial.observe_prompt and
            unchanged.observe_activity == initial.observe_activity and unchanged.observe_session == initial.observe_session and
            unchanged.observe_read_execution == initial.observe_read_execution and unchanged.before_session_transition == initial.before_session_transition);
        try t.expectEqualDeep(HandoffInterestWitness{ .starts = 1 }, previous);
        try t.expectEqualDeep(HandoffInterestWitness{}, replacement);
        try t.expectEqualDeep(pending, live.inspectPendingQueue(null).?);
        try t.expect(!live.running and !live.queue.busy() and live.store.path == null);

        try t.expect(try live.detachNativeExtension());
        try t.expectEqualDeep(HandoffInterestWitness{ .starts = 1, .stops = 1 }, previous);
        try t.expectEqualDeep(HandoffInterestWitness{}, replacement);
    }
    try t.expectEqual(@as(usize, 0), mock.index);
}

test "SDK distinguishes prompt completion, cap, cancellation and refusal without widening the run" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a,
        \\[
        \\  {"content":"completed fixture","expect":{"tools":[]}},
        \\  {"content":"limited fixture","expect":{"tools":[]}},
        \\  {"chunks":["first delta","unseen delta"],"expect":{"tools":[]}},
        \\  {"failure":"unavailable","expect":{"tools":[]}},
        \\  {"content":"recovered fixture","expect":{"tools":[]}},
        \\  {"content":"legacy next fixture","expect":{"tools":[]}}
        \\]
    );
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{
        .client = mock.client(),
        .id = "local-prompt-outcome",
        .max_turns = 1,
        .tools = &.{},
    });
    defer live.deinit();

    const OutcomeListenerFixture = struct {
        owner: *AgentSession,
        allocator: Allocator,
        action: enum { queue, cancel },
        acted: bool = false,
        action_succeeded: bool = false,
        reentry_blocked: bool = false,

        fn receive(ctx: ?*anyopaque, event: Event) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (event.kind != .text_delta or self.acted) return;
            self.acted = true;
            var nested = self.owner.promptInputWithOutcome(.{ .text = "must not re-enter" }, null);
            defer nested.deinit(self.allocator);
            self.reentry_blocked = switch (nested) {
                .not_started => |err| err == error.AgentBusy,
                else => false,
            };
            switch (self.action) {
                .queue => {
                    self.owner.followUp("keep this fictional draft queued") catch return;
                    self.action_succeeded = true;
                },
                .cancel => self.action_succeeded = self.owner.abort(),
            }
        }
    };

    var refused = live.promptInputWithOutcome(.{ .text = " " }, null);
    defer refused.deinit(a);
    try t.expectEqual(.not_started, std.meta.activeTag(refused));
    try t.expect(refused.not_started == error.EmptyPrompt);
    try t.expectEqual(@as(usize, 0), mock.index);
    try t.expectEqual(@as(usize, 0), try live.getEntryCount());

    var completed = live.promptInputWithOutcome(.{ .text = "first fictional prompt" }, null);
    defer completed.deinit(a);
    try t.expectEqual(.completed, std.meta.activeTag(completed));
    try t.expectEqualStrings("completed fixture", completed.completed.final_text);
    try t.expectEqual(@as(usize, 1), completed.completed.turns);
    try t.expect(!completed.completed.hit_turn_limit);

    var follow: OutcomeListenerFixture = .{ .owner = &live, .allocator = a, .action = .queue };
    var limited = live.promptInputWithOutcome(.{ .text = "fictional prompt with owned follow-up" }, .{ .context = &follow, .receive = OutcomeListenerFixture.receive });
    defer limited.deinit(a);
    try t.expectEqual(.turn_limit, std.meta.activeTag(limited));
    try t.expectEqualStrings("limited fixture", limited.turn_limit.final_text);
    try t.expect(limited.turn_limit.hit_turn_limit and follow.action_succeeded and follow.reentry_blocked);
    try t.expectEqual(@as(usize, 1), limited.turn_limit.turns);
    try t.expectEqual(@as(usize, 2), mock.index);
    try t.expectEqual(@as(usize, 1), live.pending());
    try t.expect(!live.state().running);
    try live.clearQueue();

    var interrupt: OutcomeListenerFixture = .{ .owner = &live, .allocator = a, .action = .cancel };
    var aborted = live.promptInputWithOutcome(.{ .text = "fictional interrupted prompt" }, .{ .context = &interrupt, .receive = OutcomeListenerFixture.receive });
    defer aborted.deinit(a);
    try t.expectEqual(.aborted, std.meta.activeTag(aborted));
    try t.expect(interrupt.action_succeeded and interrupt.reentry_blocked);
    try t.expectEqual(@as(usize, 3), mock.index);
    try t.expect(!live.state().running);

    var failed = live.promptInputWithOutcome(.{ .text = "fictional failed prompt" }, null);
    defer failed.deinit(a);
    try t.expectEqual(.run_failed, std.meta.activeTag(failed));
    try t.expect(failed.run_failed == error.ProviderUnavailable);
    try t.expectEqual(@as(usize, 4), mock.index);

    var recovered = live.promptInputWithOutcome(.{ .text = "fictional recovery prompt" }, null);
    defer recovered.deinit(a);
    try t.expectEqual(.completed, std.meta.activeTag(recovered));
    try t.expectEqualStrings("recovered fixture", recovered.completed.final_text);
    var legacy = try live.promptInput(.{ .text = "next legacy prompt" }, null);
    defer legacy.deinit(a);
    try t.expectEqualStrings("legacy next fixture", legacy.final_text);
    try t.expect(!legacy.hit_turn_limit and !live.state().running and live.store.path == null);
    try t.expectEqual(@as(usize, 6), mock.index);
    try t.expectEqual(@as(usize, 0), live.pending());
}

test "redacted native SDK prompt outcomes are authorized explicitly and delivered once" {
    const t = std.testing;
    const PromptOutcomeFixture = struct {
        lifecycle: NativeLifecycleFixture = .{},
        order: [3]NativePromptOutcome = undefined,
        count: usize = 0,
        blocked: bool = true,
        owner: ?*AgentSession = null,

        fn record(ctx: ?*anyopaque, event: NativeLifecycleEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            NativeLifecycleFixture.record(&self.lifecycle, event);
        }

        fn outcome(ctx: ?*anyopaque, event: NativePromptOutcome) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.count >= self.order.len) {
                self.blocked = false;
                return;
            }
            self.order[self.count] = event;
            self.count += 1;
            if (self.owner.?.detachNativeExtension()) |_| {
                self.blocked = false;
            } else |err| {
                if (err != error.AgentBusy) self.blocked = false;
            }
        }
    };
    var mock = try ai.mock.MockModel.loadFromJson(t.allocator, "[{\"chunks\":[\"a\",\"b\"]},{\"content\":\"exact answer\"}]");
    defer mock.deinit(t.allocator);
    var fixture: PromptOutcomeFixture = .{};
    var opts: Options = .{
        .client = mock.client(),
        .native_extension = .{
            .id = "owned.fixture",
            .manifest = NativeLifecycleFixture.manifest,
            .context = &fixture,
            .receive = PromptOutcomeFixture.record,
            .observe_prompt = PromptOutcomeFixture.outcome,
        },
    };
    try t.expectError(error.NativeExtensionNotAuthorized, createAgentSession(t.allocator, t.io, opts));
    opts.native_extension.?.manifest = "{\"id\":\"owned.fixture\",\"version\":1,\"capability\":\"lifecycle-prompt-outcomes\"}";
    {
        var session = try createAgentSession(t.allocator, t.io, opts);
        defer session.deinit();
        fixture.owner = &session;
        try t.expectError(error.EmptyPrompt, session.prompt(" ", null));
        try t.expectEqual(0, fixture.count);
        var probe = Probe{ .session = &session, .cancel = true };
        try t.expectError(error.Aborted, session.prompt("owned interruption fixture", .{ .context = &probe, .receive = Probe.receive }));
        var win = try session.prompt("owned success fixture", null);
        defer win.deinit(t.allocator);
        try t.expectEqualStrings("exact answer", win.final_text);
        try t.expectError(error.MockExhausted, session.prompt("owned failure fixture", null));
        try t.expectEqualSlices(NativePromptOutcome, &.{ .aborted, .succeeded, .failed }, fixture.order[0..fixture.count]);
        try t.expect(fixture.blocked and !probe.failed);
    }
    try t.expect(fixture.lifecycle.exact);
    try t.expectEqual(2, fixture.lifecycle.count);
    try t.expectEqual(.shutdown, fixture.lifecycle.sequence[1]);
}

test "trusted SDK activity is ordered redacted and cannot enable a tool" {
    const t = std.testing;
    const expected = [_]NativePromptActivity{
        .prompt_started, .user_entry, .assistant_entry, .tool_started, .tool_result, .assistant_entry,
    };
    const Tape = struct {
        lifecycle: NativeLifecycleFixture = .{},
        marks: [expected.len]NativePromptActivity = undefined,
        count: usize = 0,
        chunks: usize = 0,
        outcome: ?NativePromptOutcome = null,
        valid: bool = true,
        owner: ?*AgentSession = null,

        fn lifecycleEvent(ctx: ?*anyopaque, event: NativeLifecycleEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            NativeLifecycleFixture.record(&self.lifecycle, event);
        }

        fn activity(ctx: ?*anyopaque, event: NativePromptActivity) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.count >= self.marks.len or self.outcome != null) {
                self.valid = false;
                return;
            }
            self.marks[self.count] = event;
            self.count += 1;
            if (self.owner.?.detachNativeExtension()) |_| {
                self.valid = false;
            } else |err| {
                if (err != error.AgentBusy) self.valid = false;
            }
        }

        fn final(ctx: ?*anyopaque, result: NativePromptOutcome) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.outcome != null or self.count != self.marks.len) self.valid = false;
            self.outcome = result;
        }

        fn live(ctx: ?*anyopaque, event: Event) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (event.kind == .text_delta) self.chunks += 1;
        }
    };
    var mock = try ai.mock.MockModel.loadFromJson(t.allocator,
        \\[{"content":"","tool_calls":[{"id":"sealed","name":"read","arguments":{"path":"never-read-this-file"}}],"expect":{"tools":[]}},
        \\ {"chunks":["visible"," result"],"expect":{"tools":[],"last_is_error":true,"last_contains":"tool disabled: read"}}]
    );
    defer mock.deinit(t.allocator);
    var tape: Tape = .{};
    const cap = "{\"id\":\"owned.fixture\",\"version\":1,\"capability\":\"lifecycle-prompt-activity\"}";
    var opts: Options = .{
        .client = mock.client(),
        .native_extension = .{
            .id = "owned.fixture",
            .manifest = cap,
            .context = &tape,
            .receive = Tape.lifecycleEvent,
            .observe_activity = Tape.activity,
        },
    };
    try t.expectError(error.NativeExtensionNotAuthorized, createAgentSession(t.allocator, t.io, opts));
    opts.native_extension.?.observe_prompt = Tape.final;
    opts.native_extension.?.manifest = "{\"id\":\"owned.fixture\",\"version\":1,\"capability\":\"lifecycle-prompt-outcomes\"}";
    try t.expectError(error.NativeExtensionNotAuthorized, createAgentSession(t.allocator, t.io, opts));
    try t.expectEqual(@as(usize, 0), tape.lifecycle.count);
    opts.native_extension.?.manifest = cap;
    {
        var session = try createAgentSession(t.allocator, t.io, opts);
        defer session.deinit();
        tape.owner = &session;
        try t.expectError(error.EmptyPrompt, session.prompt(" ", null));
        try t.expectEqual(@as(usize, 0), tape.count);
        try t.expectEqual(@as(?NativePromptOutcome, null), tape.outcome);
        var result = try session.prompt("Synthetic caller text", .{ .context = &tape, .receive = Tape.live });
        defer result.deinit(t.allocator);
        try t.expectEqualStrings("visible result", result.final_text);
        try t.expectEqualSlices(NativePromptActivity, &expected, tape.marks[0..tape.count]);
        try t.expectEqual(@as(?NativePromptOutcome, .succeeded), tape.outcome);
        try t.expectEqual(@as(usize, 2), tape.chunks);
        try t.expect(tape.valid and session.state().active_tools.count() == 0);
    }
    try t.expect(tape.lifecycle.exact);
    try t.expectEqual(@as(usize, 2), tape.lifecycle.count);
    try t.expectEqual(.shutdown, tape.lifecycle.sequence[1]);
}

test "native read execution requires a matching inert v2 interest" {
    const t = std.testing;
    const Fixture = struct {
        fn lifecycle(ctx: ?*anyopaque, _: NativeLifecycleEvent) void {
            const count: *usize = @ptrCast(@alignCast(ctx.?));
            count.* += 1;
        }

        fn execution(_: ?*anyopaque, _: NativeReadExecution) void {}
    };
    const manifest = "{\"id\":\"owned.read\",\"version\":2,\"capabilities\":[\"lifecycle\",\"read-execution\"]}";
    var mock = try ai.mock.MockModel.loadFromJson(t.allocator, "[]");
    defer mock.deinit(t.allocator);
    var calls: usize = 0;
    var options: Options = .{
        .client = mock.client(),
        .native_extension = .{
            .id = "owned.read",
            .manifest = manifest,
            .context = &calls,
            .receive = Fixture.lifecycle,
        },
    };
    try t.expectError(error.NativeExtensionNotAuthorized, createAgentSession(t.allocator, t.io, options));
    options.native_extension.?.observe_read_execution = Fixture.execution;
    options.native_extension.?.manifest = "{\"id\":\"owned.read\",\"version\":1,\"capability\":\"lifecycle\"}";
    try t.expectError(error.NativeExtensionNotAuthorized, createAgentSession(t.allocator, t.io, options));
    options.native_extension.?.manifest = "{\"id\":\"owned.read\",\"version\":2,\"capabilities\":[\"read-execution\"]}";
    try t.expectError(error.NativeExtensionNotAuthorized, createAgentSession(t.allocator, t.io, options));
    options.native_extension.?.manifest = "{\"id\":\"owned.read\",\"version\":2,\"capabilities\":[\"lifecycle\",\"read-execution\",\"read-execution\"]}";
    try t.expectError(error.InvalidNativeExtensionManifest, createAgentSession(t.allocator, t.io, options));
    try t.expectEqual(@as(usize, 0), calls);

    options.native_extension.?.manifest = manifest;
    {
        var session = try createAgentSession(t.allocator, t.io, options);
        defer session.deinit();
        try t.expectEqual(@as(usize, 1), calls);
        try t.expectEqual(@as(usize, 0), session.state().active_tools.count());
    }
    try t.expectEqual(@as(usize, 2), calls);
    try t.expectEqual(@as(usize, 0), mock.index);
}

test "native read execution brackets admitted file attempts but not denial or malformed input" {
    const t = std.testing;
    const a = t.allocator;
    const Tape = struct {
        want: []const NativeReadExecution,
        phase: enum { idle, called, settled } = .idle,
        seen: usize = 0,
        clean: bool = true,
        owner: ?*AgentSession = null,

        fn lifecycle(_: ?*anyopaque, _: NativeLifecycleEvent) void {}

        fn execution(ctx: ?*anyopaque, kind: NativeReadExecution) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.phase != .called or self.seen >= self.want.len or self.want[self.seen] != kind) {
                self.clean = false;
                return;
            }
            self.seen += 1;
            if (self.owner.?.detachNativeExtension()) |_| {
                self.clean = false;
            } else |err| {
                if (err != error.AgentBusy) self.clean = false;
            }
        }

        fn event(ctx: ?*anyopaque, value: Event) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (value.kind) {
                .tool_call => {
                    if (self.phase != .idle or self.seen != 0) self.clean = false;
                    self.phase = .called;
                },
                .tool_result => {
                    if (self.phase != .called or self.seen != self.want.len) self.clean = false;
                    self.phase = .settled;
                },
                else => {},
            }
        }
    };
    const Case = struct {
        args: []const u8,
        last: []const u8,
        allowed: bool = true,
        failed: bool = false,
        observed: bool = false,
        check_detach: bool = false,

        fn steps(comptime self: @This(), comptime call_id: []const u8) []const u8 {
            const tools = if (self.allowed) "[\"read\"]" else "[]";
            const failed = if (self.failed) "true" else "false";
            return "{\"expect\":{\"tools\":" ++ tools ++
                "},\"tool_calls\":[{\"id\":\"" ++ call_id ++ "\",\"name\":\"read\",\"arguments\":" ++ self.args ++ "}]}" ++
                ",{\"content\":\"fixture done\",\"expect\":{\"last_tool_call_id\":\"" ++ call_id ++
                "\",\"last_contains\":\"" ++ self.last ++ "\",\"last_is_error\":" ++ failed ++ "}}";
        }
    };
    const cases = [_]Case{
        .{ .args = "{\"path\":\"owned.txt\"}", .last = "fictional fixture bytes", .observed = true, .check_detach = true },
        .{ .args = "{\"path\":\"owned.txt\"}", .last = "tool disabled: read", .allowed = false, .failed = true },
        .{ .args = "{\"path\":7}", .last = "invalid parameters", .failed = true },
        .{ .args = "{\"path\":\"\"}", .last = "missing path", .failed = true },
        .{ .args = "{\"path\":\"owned.txt\",\"offset\":0}", .last = "ExpectedPositiveLineNumber", .failed = true },
        .{ .args = "{\"path\":\"owned.txt\",\"limit\":0}", .last = "ExpectedPositiveLineNumber", .failed = true },
        .{ .args = "{\"path\":\"owned.txt\",\"offset\":9}", .last = "beyond end of file", .failed = true, .observed = true },
    };
    var temporary = t.tmpDir(.{});
    defer temporary.cleanup();
    try temporary.dir.writeFile(t.io, .{ .sub_path = "owned.txt", .data = "fictional fixture bytes\n" });
    var path: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = path[0..try temporary.dir.realPath(t.io, &path)];
    inline for (cases) |case| {
        const script = comptime "[" ++ case.steps("read-first") ++
            (if (case.check_detach) "," ++ case.steps("read-detached") else "") ++ "]";
        var mock = try ai.mock.MockModel.loadFromJson(a, script);
        defer mock.deinit(a);
        var tape: Tape = .{ .want = if (case.observed) &.{ .started, .finished } else &.{} };
        var session = try createAgentSession(a, t.io, .{
            .client = mock.client(),
            .cwd = dir,
            .tools = if (case.allowed) &.{.read} else &.{},
            .native_extension = .{
                .id = "owned.read",
                .manifest = "{\"id\":\"owned.read\",\"version\":2,\"capabilities\":[\"lifecycle\",\"read-execution\"]}",
                .context = &tape,
                .receive = Tape.lifecycle,
                .observe_read_execution = Tape.execution,
            },
        });
        defer session.deinit();
        tape.owner = &session;
        const listener: Listener = .{ .context = &tape, .receive = Tape.event };
        var result = try session.prompt("Read only the owned synthetic fixture", listener);
        defer result.deinit(a);
        try t.expectEqualStrings("fixture done", result.final_text);
        try t.expect(tape.clean and tape.phase == .settled and tape.seen == tape.want.len);
        try t.expectEqual(case.allowed, session.state().active_tools.contains(.read));

        if (case.check_detach) {
            try t.expect(try session.detachNativeExtension());
            tape.want = &.{};
            tape.phase = .idle;
            tape.seen = 0;
            var after = try session.prompt("Read the same fixture after detach", listener);
            defer after.deinit(a);
            try t.expectEqualStrings("fixture done", after.final_text);
            try t.expect(tape.clean and tape.phase == .settled and tape.seen == 0);
            try t.expect(session.state().active_tools.contains(.read));
        }
        try t.expectEqual(@as(usize, if (case.check_detach) 4 else 2), mock.index);
    }
}

test "native SDK read execution reports no marks for a granted but aborted call" {
    const t = std.testing;
    const a = t.allocator;
    const Witness = struct {
        owner: ?*AgentSession = null,
        calls: usize = 0,
        results: usize = 0,
        executions: usize = 0,
        abort_accepted: bool = false,
        rejected: bool = false,

        fn lifecycle(_: ?*anyopaque, _: NativeLifecycleEvent) void {}

        fn execution(ctx: ?*anyopaque, _: NativeReadExecution) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.executions += 1;
        }

        fn receive(ctx: ?*anyopaque, event: Event) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            switch (event.kind) {
                .tool_call => {
                    self.calls += 1;
                    self.abort_accepted = self.owner.?.abort();
                },
                .tool_result => {
                    self.results += 1;
                    self.rejected = event.is_error and std.mem.eql(u8, event.text, "Aborted before execution");
                },
                else => {},
            }
        }
    };
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "owned-abort.txt", .data = "fictional granted read fixture\n" });
    var path: [Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = path[0..try tmp.dir.realPath(t.io, &path)];
    var mock = try ai.mock.MockModel.loadFromJson(a,
        \\[{"expect":{"tools":["read"]},"tool_calls":[{"id":"owned-abort","name":"read","arguments":{"path":"owned-abort.txt"}}]}]
    );
    defer mock.deinit(a);
    var witness: Witness = .{};
    var session = try createAgentSession(a, t.io, .{
        .client = mock.client(),
        .cwd = cwd,
        .tools = &.{.read},
        .native_extension = .{
            .id = "owned.read-abort",
            .manifest = "{\"id\":\"owned.read-abort\",\"version\":2,\"capabilities\":[\"lifecycle\",\"read-execution\"]}",
            .context = &witness,
            .receive = Witness.lifecycle,
            .observe_read_execution = Witness.execution,
        },
    });
    defer session.deinit();
    witness.owner = &session;
    try t.expectError(error.Aborted, session.prompt("Abort the owned fixture before execution", .{ .context = &witness, .receive = Witness.receive }));
    try t.expect(witness.abort_accepted and witness.rejected);
    try t.expectEqual(@as(usize, 1), witness.calls);
    try t.expectEqual(@as(usize, 1), witness.results);
    try t.expectEqual(@as(usize, 0), witness.executions);
    try t.expectEqual(@as(usize, 1), mock.index);
    try t.expect(session.state().active_tools.contains(.read));
}

test "SDK read veto follows admission and suppresses the actual reader and its observer" {
    const t = std.testing;
    const a = t.allocator;
    const body = "fictional admitted read body";
    const valid = "{\"path\":\"read-policy.txt\"}";
    const Mark = enum { tool_call, decision, started, opened, body_read, finished, tool_result };
    const rejected: []const Mark = &.{ .tool_call, .tool_result };
    const vetoed: []const Mark = &.{ .tool_call, .decision, .tool_result };
    const permitted: []const Mark = &.{ .tool_call, .decision, .started, .opened, .body_read, .finished, .tool_result };
    const default_read: []const Mark = &.{ .tool_call, .started, .opened, .body_read, .finished, .tool_result };
    const ReadVetoWitness = struct {
        // Preserve the original Io backend and userdata. Only this test's
        // exact owned file is forwarded, on the synchronous call thread.
        threadlocal var io_probe: ?*@This() = null;
        const OpenSig = @typeInfo(@typeInfo(@FieldType(Io.VTable, "dirOpenFile")).pointer.child).@"fn";
        const ReadSig = @typeInfo(@typeInfo(@FieldType(Io.VTable, "fileReadPositional")).pointer.child).@"fn";

        owner: ?*AgentSession = null,
        file_path: []const u8,
        expected_text: []const u8,
        exact_text: bool,
        expect_error: bool,
        choice: ReadPolicyDecision,
        trace: [7]Mark = undefined,
        used: usize = 0,
        opens: usize = 0,
        reads: usize = 0,
        opened: ?Io.File = null,
        clean: bool = true,

        fn record(self: *@This(), mark: Mark) void {
            if (self.used == self.trace.len) {
                self.clean = false;
                return;
            }
            self.trace[self.used] = mark;
            self.used += 1;
        }

        fn openBody(userdata: ?*anyopaque, dir: Io.Dir, path: []const u8, options: OpenSig.params[3].type.?) OpenSig.return_type.? {
            const self = io_probe orelse return error.FileNotFound;
            self.opens += 1;
            self.record(.opened);
            if (!std.mem.eql(u8, path, self.file_path)) {
                self.clean = false;
                return error.FileNotFound;
            }
            const file = try t.io.vtable.dirOpenFile(userdata, dir, path, options);
            self.opened = file;
            return file;
        }

        fn readBody(userdata: ?*anyopaque, file: Io.File, data: ReadSig.params[2].type.?, offset: u64) ReadSig.return_type.? {
            const self = io_probe orelse return error.NotOpenForReading;
            if (self.reads == 0) self.record(.body_read);
            self.reads += 1;
            if (self.opened == null or self.opened.?.handle != file.handle) {
                self.clean = false;
                return error.NotOpenForReading;
            }
            return t.io.vtable.fileReadPositional(userdata, file, data, offset);
        }

        fn decide(raw: ?*anyopaque) ReadPolicyDecision {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.record(.decision);
            const owner = self.owner.?;
            if (!owner.state().running or !owner.queue.busy()) self.clean = false;
            t.expectError(error.AgentBusy, owner.setActiveTools(&.{})) catch {
                self.clean = false;
            };
            return self.choice;
        }

        fn lifecycle(_: ?*anyopaque, _: NativeLifecycleEvent) void {}

        fn execution(raw: ?*anyopaque, kind: NativeReadExecution) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.record(switch (kind) {
                .started => .started,
                .finished => .finished,
            });
        }

        fn event(raw: ?*anyopaque, value: Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            switch (value.kind) {
                .tool_call => self.record(.tool_call),
                .tool_result => {
                    self.record(.tool_result);
                    const matches = if (self.exact_text)
                        std.mem.eql(u8, value.text, self.expected_text)
                    else
                        std.mem.indexOf(u8, value.text, self.expected_text) != null;
                    if (!matches or value.is_error != self.expect_error or value.read_truncation != null)
                        self.clean = false;
                },
                else => {},
            }
        }
    };

    const Case = struct {
        args: []const u8 = valid,
        result: []const u8,
        trace: []const Mark = rejected,
        grant: bool = true,
        active: bool = true,
        policy: ?ReadPolicyDecision = .deny,
        expect_error: bool = true,
        exact_text: bool = true,
        body_read: bool = false,

        fn script(comptime self: @This()) []const u8 {
            const enabled = if (self.grant and self.active) "[\"read\"]" else "[]";
            const failed = if (self.expect_error) "true" else "false";
            return "[{\"expect\":{\"tools\":" ++ enabled ++
                "},\"tool_calls\":[{\"id\":\"read-policy\",\"name\":\"read\",\"arguments\":" ++ self.args ++ "}]}" ++
                ",{\"content\":\"fictional read complete\",\"expect\":{\"last_tool_call_id\":\"read-policy\",\"last_contains\":\"" ++
                self.result ++ "\",\"last_is_error\":" ++ failed ++ "}}]";
        }
    };
    const cases = [_]Case{
        .{ .result = "tool disabled: read", .grant = false, .policy = .permit },
        .{ .result = "tool disabled: read", .active = false, .policy = .permit },
        .{ .args = "{\"path\":7}", .result = "invalid parameters", .exact_text = false },
        .{ .args = "{\"path\":\"file://\"}", .result = "read failed: InvalidFileUrl" },
        .{ .args = "{\"path\":\"read-policy.txt\",\"offset\":0}", .result = "read failed: ExpectedPositiveLineNumber" },
        .{ .args = "{\"path\":\"read-policy.txt\",\"limit\":0}", .result = "read failed: ExpectedPositiveLineNumber" },
        .{ .result = "read denied by host policy", .trace = vetoed },
        .{ .result = body, .trace = permitted, .policy = .permit, .expect_error = false, .body_read = true },
        .{ .result = body, .trace = default_read, .policy = null, .expect_error = false, .body_read = true },
        .{
            .args = "{\"path\":\"read-policy.txt\",\"offset\":9}",
            .result = "beyond end of file",
            .trace = permitted,
            .policy = .permit,
            .exact_text = false,
            .body_read = true,
        },
    };

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "read-policy.txt", .data = body });
    var cwd_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const cwd = cwd_buffer[0..try tmp.dir.realPath(t.io, &cwd_buffer)];
    const expected_path = try std.fs.path.resolve(a, &.{ cwd, "read-policy.txt" });
    defer a.free(expected_path);
    var vtable = t.io.vtable.*;
    vtable.dirOpenFile = ReadVetoWitness.openBody;
    vtable.fileReadPositional = ReadVetoWitness.readBody;
    const measured_io: Io = .{ .userdata = t.io.userdata, .vtable = &vtable };

    inline for (cases) |case| {
        var mock = try ai.mock.MockModel.loadFromJson(a, comptime case.script());
        defer mock.deinit(a);
        var witness: ReadVetoWitness = .{
            .file_path = expected_path,
            .expected_text = case.result,
            .exact_text = case.exact_text,
            .expect_error = case.expect_error,
            .choice = case.policy orelse .deny,
        };
        var owner = try createAgentSession(a, measured_io, .{
            .client = mock.client(),
            .cwd = cwd,
            .tools = if (case.grant) &.{.read} else &.{},
            .read_policy = if (case.policy != null) .{ .context = &witness, .decide = ReadVetoWitness.decide } else null,
            .native_extension = .{
                .id = "owned.read-policy",
                .manifest = "{\"id\":\"owned.read-policy\",\"version\":2,\"capabilities\":[\"lifecycle\",\"read-execution\"]}",
                .context = &witness,
                .receive = ReadVetoWitness.lifecycle,
                .observe_read_execution = ReadVetoWitness.execution,
            },
        });
        defer owner.deinit();
        if (!case.active) try owner.setActiveTools(&.{});
        witness.owner = &owner;
        try t.expect(ReadVetoWitness.io_probe == null);
        ReadVetoWitness.io_probe = &witness;
        defer ReadVetoWitness.io_probe = null;
        var result = try owner.prompt("Inspect the owned synthetic fixture", .{ .context = &witness, .receive = ReadVetoWitness.event });
        defer result.deinit(a);
        try t.expectEqualStrings("fictional read complete", result.final_text);
        try t.expectEqualSlices(Mark, case.trace, witness.trace[0..witness.used]);
        try t.expectEqual(@as(usize, @intFromBool(case.body_read)), witness.opens);
        try t.expectEqual(case.body_read, witness.reads != 0);
        try t.expect(witness.clean and !owner.state().running and owner.pending() == 0);
        try t.expectEqual(case.grant, owner.getGrantedTools().contains(.read));
        try t.expectEqual(case.grant and case.active, owner.getActiveTools().contains(.read));
        try t.expectEqual(@as(usize, 2), mock.index);
    }
}

test "native session observation flags are explicit independent and bounded" {
    const t = std.testing;
    const cases = [_]struct {
        bytes: []const u8,
        version: i64,
        mask: ?error{ InvalidNativeExtensionManifest, NativeExtensionNotAuthorized } = null,
    }{
        .{ .bytes = "{\"capability\":\"lifecycle\"}", .version = 1 },
        .{ .bytes = "{\"capability\":\"lifecycle-prompt-activity\"}", .version = 1 },
        .{ .bytes = "{\"capabilities\":[\"session-transitions\",\"lifecycle\"]}", .version = 2 },
        .{ .bytes = "{\"capabilities\":[\"lifecycle\",\"prompt-outcomes\",\"prompt-activity\",\"session-transitions\"]}", .version = 2 },
        .{ .bytes = "{\"capabilities\":[\"lifecycle\",\"lifecycle\"]}", .version = 2, .mask = error.InvalidNativeExtensionManifest },
        .{ .bytes = "{\"capabilities\":[\"lifecycle\",\"prompt-activity\"]}", .version = 2, .mask = error.NativeExtensionNotAuthorized },
        .{ .bytes = "{\"capabilities\":[\"session-transitions\"]}", .version = 2, .mask = error.NativeExtensionNotAuthorized },
        .{ .bytes = "{\"capabilities\":[\"lifecycle\",\"*\",\"session-transitions\"]}", .version = 2, .mask = error.NativeExtensionNotAuthorized },
        .{ .bytes = "{\"capability\":\"lifecycle\"}", .version = 2, .mask = error.InvalidNativeExtensionManifest },
    };
    for (cases, 0..) |case, i| {
        const parsed = try std.json.parseFromSlice(std.json.Value, t.allocator, case.bytes, .{});
        defer parsed.deinit();
        if (case.mask) |reason| {
            try t.expectError(reason, manifestInterests(parsed.value, case.version));
            continue;
        }
        const got = try manifestInterests(parsed.value, case.version);
        try t.expect(got.contains(.lifecycle));
        try t.expectEqual(i == 1 or i == 3, got.contains(.prompt_outcomes));
        try t.expectEqual(i == 1 or i == 3, got.contains(.prompt_activity));
        try t.expectEqual(i >= 2, got.contains(.session_transitions));
    }
}

test "trusted session markers follow only committed native changes" {
    const t = std.testing;
    const a = t.allocator;
    const expected: []const NativeSessionChange = &.{ .renamed, .tree_moved, .tree_moved, .forked, .switched, .compacted, .cloned, .created, .imported };
    const Tape = struct {
        lifecycle: NativeLifecycleFixture = .{},
        kinds: [expected.len]NativeSessionChange = undefined,
        count: usize = 0,
        clean: bool = true,
        owner: ?*AgentSession = null,

        fn life(context: ?*anyopaque, event: NativeLifecycleEvent) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            NativeLifecycleFixture.record(&self.lifecycle, event);
        }

        fn did(context: ?*anyopaque, kind: NativeSessionChange) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (self.count == self.kinds.len) {
                self.clean = false;
                return;
            }
            self.kinds[self.count] = kind;
            self.count += 1;
            if (self.owner.?.newSession()) |_| {
                self.clean = false;
            } else |reason| {
                if (reason != error.AgentBusy) self.clean = false;
            }
        }
    };
    const QueueWitness = struct {
        session: *AgentSession,
        assistant_callbacks: usize = 0,
        failure: ?anyerror = null,

        const draft_text = "pending fictional input";

        fn receive(context: ?*anyopaque, event: Event) void {
            if (event.kind != .assistant) return;
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.assistant_callbacks += 1;
            if (self.assistant_callbacks != 1) return;
            self.session.steer(draft_text) catch |reason| {
                self.failure = reason;
            };
        }
    };
    var temp = t.tmpDir(.{});
    defer temp.cleanup();
    var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = path_buf[0..try temp.dir.realPath(t.io, &path_buf)];
    var mock = try ai.mock.MockModel.loadFromJson(a, "[{\"content\":\"first\"},{\"content\":\"second\"}]");
    defer mock.deinit(a);
    var tape: Tape = .{};
    var options: Options = .{
        .client = mock.client(),
        .id = "literal.jsonl",
        .model = "offline",
        .directory = dir,
        .max_turns = 1,
        .native_extension = .{
            .id = "owned.fixture",
            .manifest = "{\"id\":\"owned.fixture\",\"version\":1,\"capability\":\"lifecycle\"}",
            .context = &tape,
            .receive = Tape.life,
            .observe_session = Tape.did,
        },
    };
    try t.expectError(error.NativeExtensionNotAuthorized, createAgentSession(a, t.io, options));
    options.native_extension.?.manifest = "{\"id\":\"owned.fixture\",\"version\":2,\"capabilities\":[\"lifecycle\",\"session-transitions\"]}";
    {
        var live = try createAgentSession(a, t.io, options);
        defer live.deinit();
        tape.owner = &live;
        try t.expect((try live.compact(.{ .keep_recent = 2 })) == null);
        try t.expectError(error.InvalidSessionName, live.setSessionName("bad\x1b"));
        try live.setSessionName("Fictional dispatch");
        try live.setSessionName("Fictional dispatch");
        try t.expectError(error.TurnAlreadyFinished, live.steer(QueueWitness.draft_text));
        try t.expectEqual(@as(usize, 0), live.pending());

        // Queue during the actual public assistant callback. The one-turn
        // limit leaves the draft pending rather than delivering it as history.
        var witness: QueueWitness = .{ .session = &live };
        var first = try live.prompt("first request", .{ .context = &witness, .receive = QueueWitness.receive });
        defer first.deinit(a);
        if (witness.failure) |reason| return reason;
        try t.expectEqual(@as(usize, 1), witness.assistant_callbacks);
        try t.expect(first.hit_turn_limit);
        try t.expectEqualStrings("first", first.final_text);
        try t.expectEqual(@as(usize, 2), try live.getEntryCount());
        try t.expectEqual(@as(usize, 1), live.pending());
        var pending = try live.getQueue(a);
        defer pending.deinit();
        try t.expectEqual(@as(usize, 1), pending.steering.len);
        try t.expectEqualStrings(QueueWitness.draft_text, pending.steering[0]);
        try t.expectEqual(@as(usize, 0), pending.follow_up.len);

        try t.expectError(error.PendingMessages, live.cloneSession());
        try t.expectEqual(@as(usize, 1), live.pending());
        try live.clearQueue();
        try t.expectEqual(@as(usize, 0), live.pending());

        var second = try live.prompt("second request", null);
        defer second.deinit(a);
        try t.expect(!second.hit_turn_limit);
        try t.expectEqualStrings("second", second.final_text);
        try t.expectEqual(@as(usize, 2), mock.index);
        try t.expectError(error.UnknownEntry, live.selectLeaf("missing"));
        try live.selectLeaf("m2");
        try live.selectLeaf("m2");
        var estimate = try live.previewTreeNavigation(a, "m4");
        estimate.deinit();
        var move = try live.navigateTree(a, "m4");
        move.deinit();
        const draft = try live.forkBefore(a, "m3");
        defer a.free(draft);
        try t.expectEqualStrings("second request", draft);
        try t.expectError(error.SelectedSessionNotFound, live.switchSession("missing"));
        try live.switchSession("literal.jsonl");
        try live.switchSession("literal.jsonl");
        var seed = try live.getEntries(a);
        defer seed.deinit();
        try t.expectEqual(@as(usize, 4), seed.entries.len);
        for (seed.entries) |entry| try t.expectEqual(.message, entry.kind);
        const archive = try live.exportTreeJsonl(a);
        defer a.free(archive);

        try t.expect((try live.compact(.{ .keep_recent = 2 })) != null);
        try live.cloneSession();
        var before_refusal = try live.getEntries(a);
        defer before_refusal.deinit();
        const events_before_refusal = tape.count;
        const saved_before_refusal = live.store.session.saved_hash;
        if (live.exportTreeJsonl(a)) |unexpected| {
            a.free(unexpected);
            return error.ExpectedTreeProjectionRefusal;
        } else |reason| {
            try t.expect(reason == error.TreeRequiresProjection);
        }
        var after_refusal = try live.getEntries(a);
        defer after_refusal.deinit();
        try t.expectEqualStrings(before_refusal.session_id, after_refusal.session_id);
        try t.expectEqualStrings(before_refusal.name, after_refusal.name);
        try t.expectEqualDeep(before_refusal.leaf, after_refusal.leaf);
        try t.expectEqualDeep(before_refusal.entries, after_refusal.entries);
        try t.expectEqualDeep(saved_before_refusal, live.store.session.saved_hash);
        try live.store.ensureCurrent(t.io);
        try t.expectEqual(events_before_refusal, tape.count);

        try live.newSession();
        try live.importJsonl(archive, .tree);
        try t.expectEqual(@as(usize, 4), try live.getEntryCount());
        try t.expect(tape.clean);
        try t.expectEqualSlices(NativeSessionChange, expected, tape.kinds[0..tape.count]);
    }
    try t.expect(tape.lifecycle.exact);
    try t.expectEqual(@as(usize, 2), tape.lifecycle.count);
}

test "SDK explicit branch model groups recover complete representable charges after rounded overflow" {
    const t = std.testing;
    const a = t.allocator;
    const BranchRepresentableChargeRows = struct {
        fn append(stored: *agent.Session, parent: ?[]const u8, amount: ?f64, known_usage: bool) ![]const u8 {
            return stored.append(.{
                .id = "",
                .parent_id = parent,
                .role = "assistant",
                .content = "fictional typed receipt",
                .provider = "fixture-provider",
                .api = "fixture-api",
                .model = "owned-branch-charge",
                .usage = if (known_usage) .{
                    .input = 2,
                    .output = 1,
                    .cost = if (amount) |price| .{ .total = price, .totalFromProvider = true } else null,
                } else null,
            });
        }
    };
    const cases = [_]struct {
        inputs: []const u64,
        exact_amount: u64,
        forward_rounded: ?u64 = null,
    }{
        .{ .inputs = &.{ 0x7feffffffffffffd, 0x7c90000000000000, 0x7ca8000000000000 }, .exact_amount = 0x7fefffffffffffff },
        .{ .inputs = &.{ 0x7feffffffffffff9, 0x7c90000000000000, 0x7ca8000000000000, 0x7ca8000000000000, 0x7ca8000000000000 }, .exact_amount = 0x7feffffffffffffe },
        .{ .inputs = &.{ 0x3ff0000000000000, 0x3ca0000000000000, 0x3ca0000000000000 }, .exact_amount = 0x3ff0000000000001, .forward_rounded = 0x3ff0000000000000 },
    };
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    for (cases) |example| {
        for ([_]bool{ false, true }) |reverse| {
            var live = try createAgentSession(a, t.io, .{ .client = mock.client(), .id = "fixture-representable-branch" });
            defer live.deinit();
            const stored = &live.store.session;
            const active = try stored.appendMessage(null, "user", "unrelated active sibling", null, null);
            var tip: ?[]const u8 = null;
            for (0..example.inputs.len) |position| {
                const index = if (reverse) example.inputs.len - 1 - position else position;
                const amount: f64 = @bitCast(example.inputs[index]);
                tip = try BranchRepresentableChargeRows.append(stored, tip, amount, true);
            }
            try live.selectLeaf(active);
            stored.dirty = false;
            const checkpoint = try live.checkpointActiveHistory();
            const before = try stored.toJsonl(a);
            defer a.free(before);
            {
                var selected = try live.branchModelStats(a, .{ .entry = tip.? });
                defer selected.deinit();
                try t.expectEqual(@as(usize, 1), selected.groups.len);
                const group = selected.groups[0];
                try t.expectEqualStrings("owned-branch-charge", group.model.?);
                try t.expectEqual(example.inputs.len, group.byKind.assistant);
                try t.expectEqual(example.inputs.len, group.totals.usageRecords);
                try t.expectEqual(example.inputs.len, group.totals.costRecords);
                try t.expectEqual(example.inputs.len, group.totals.providerBilledRecords);
                try t.expectEqual(3 * @as(u64, @intCast(example.inputs.len)), group.totals.tokens.total);
                try t.expect(group.totals.usageComplete and group.totals.cost == .float);
                try t.expectEqual(.reported, group.totals.costBasis);
                const legacy_bits: ?u64 = if (reverse) example.exact_amount else example.forward_rounded;
                try t.expectEqual(legacy_bits orelse example.exact_amount, @as(u64, @bitCast(group.totals.cost.float)));

                var legacy = try live.modelStats(a);
                defer legacy.deinit();
                try t.expectEqual(@as(usize, 1), legacy.groups.len);
                const whole = legacy.groups[0].totals;
                if (legacy_bits) |want| {
                    try t.expect(whole.cost == .float);
                    try t.expectEqual(want, @as(u64, @bitCast(whole.cost.float)));
                    try t.expectEqual(.reported, whole.costBasis);
                } else {
                    try t.expect(whole.cost == .null);
                    try t.expectEqual(.unknown, whole.costBasis);
                }
            }
            const after = try stored.toJsonl(a);
            defer a.free(after);
            try t.expectEqualStrings(before, after);
            try t.expectEqualDeep(checkpoint, try live.checkpointActiveHistory());
            try t.expectEqualStrings(active, live.state().active_leaf.?);
            try t.expect(!stored.dirty and live.store.path == null);

            if (example.exact_amount == 0x7fefffffffffffff) {
                const least: f64 = @bitCast(@as(u64, 1));
                const next_tips = [_][]const u8{
                    try BranchRepresentableChargeRows.append(stored, tip, least, true),
                    try BranchRepresentableChargeRows.append(stored, tip, null, true),
                    try BranchRepresentableChargeRows.append(stored, tip, null, false),
                    try BranchRepresentableChargeRows.append(stored, tip, -1, true),
                };
                try live.selectLeaf(active);
                if (!reverse) {
                    // A malformed typed amount is not an invitation to heal a rounded infinity.
                    var malformed = try live.branchModelStats(a, .{ .entry = next_tips[3] });
                    defer malformed.deinit();
                    try t.expect(malformed.groups[0].totals.cost == .null);
                    try t.expectEqual(.unknown, malformed.groups[0].totals.costBasis);
                }
                for (next_tips[0..3]) |refused_tip| {
                    var result = try live.branchModelStats(a, .{ .entry = refused_tip });
                    defer result.deinit();
                    try t.expectEqual(@as(usize, 1), result.groups.len);
                    try t.expectEqual(@as(usize, 4), result.groups[0].byKind.assistant);
                    try t.expect(result.groups[0].totals.cost == .null);
                    try t.expectEqual(.unknown, result.groups[0].totals.costBasis);
                }
                try t.expectEqualStrings(active, live.state().active_leaf.?);
            }
        }
    }
    try t.expectEqual(@as(usize, 0), mock.index);
}

test "SDK explicit branch model groups withhold only unrepresentable finite charge sums" {
    const t = std.testing;
    const a = t.allocator;
    const BranchCostReadWitness = struct {
        calls: usize = 0,

        fn complete(raw: *anyopaque, _: Allocator, _: []const ai.ChatMessage, _: []const u8) anyerror!ai.ModelResponse {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            return error.UnexpectedBranchCostModelCall;
        }
    };
    var witness: BranchCostReadWitness = .{};
    var live = try createAgentSession(a, t.io, .{
        .client = .{ .ptr = &witness, .completeFn = BranchCostReadWitness.complete },
        .id = "fixture-branch-cost-ceiling",
    });
    defer live.deinit();
    const stored = &live.store.session;
    const maximum = std.math.floatMax(f64);
    const half = maximum / 2.0;
    const cases = [_]struct { model: []const u8, amounts: []const f64, beyond_ceiling: bool }{
        .{ .model = "max-then-small", .amounts = &.{ maximum, 1 }, .beyond_ceiling = true },
        .{ .model = "small-then-max", .amounts = &.{ 1, maximum }, .beyond_ceiling = true },
        .{ .model = "lost-middle-small", .amounts = &.{ half, 1, half }, .beyond_ceiling = true },
        .{ .model = "last-small", .amounts = &.{ half, half, 1 }, .beyond_ceiling = true },
        .{ .model = "max-then-zero", .amounts = &.{ maximum, 0 }, .beyond_ceiling = false },
        .{ .model = "zero-then-max", .amounts = &.{ 0, maximum }, .beyond_ceiling = false },
        .{ .model = "two-halves-exact-max", .amounts = &.{ half, half }, .beyond_ceiling = false },
        .{ .model = "ordinary-rounding", .amounts = &.{ 0.1, 0.2 }, .beyond_ceiling = false },
    };
    const common = try stored.append(.{
        .id = "",
        .parent_id = null,
        .role = "assistant",
        .content = "fictional common sub-ceiling receipt",
        .provider = "fixture-provider",
        .api = "fixture-api",
        .model = "common-finite",
        .usage = .{ .input = 1, .output = 1, .cost = .{ .total = 0.25, .totalFromProvider = true } },
    });
    const active = try stored.appendMessage(common, "user", "fictional unrelated active sibling", null, null);
    var tips: [cases.len][]const u8 = undefined;
    for (cases, &tips) |example, *tip| {
        var parent = common;
        for (example.amounts) |amount| {
            parent = try stored.append(.{
                .id = "",
                .parent_id = parent,
                .role = "assistant",
                .content = "fictional branch cost receipt",
                .provider = "fixture-provider",
                .api = "fixture-api",
                .model = example.model,
                .usage = .{ .input = 2, .output = 1, .cost = .{ .total = amount, .totalFromProvider = true } },
            });
        }
        tip.* = parent;
    }
    try live.selectLeaf(active);
    stored.dirty = false;
    const checkpoint = try live.checkpointActiveHistory();
    const before = try stored.toJsonl(a);
    defer a.free(before);

    var legacy = try live.modelStats(a);
    defer legacy.deinit();
    try t.expectEqual(@as(usize, cases.len + 1), legacy.groups.len);
    for (cases, tips, 0..) |example, tip, i| {
        var branch = try live.branchModelStats(a, .{ .entry = tip });
        defer branch.deinit();
        try t.expectEqual(@as(usize, 2), branch.groups.len);
        try t.expectEqualStrings("common-finite", branch.groups[0].model.?);
        try t.expectEqualDeep(std.json.Value{ .float = 0.25 }, branch.groups[0].totals.cost);
        try t.expectEqual(.reported, branch.groups[0].totals.costBasis);
        const group = branch.groups[1];
        const legacy_group = legacy.groups[i + 1];
        try t.expectEqualStrings(example.model, group.model.?);
        try t.expectEqualStrings(example.model, legacy_group.model.?);
        var rounded: f64 = 0;
        for (example.amounts) |amount| rounded += amount;
        try t.expect(std.math.isFinite(rounded));
        try t.expectEqualDeep(std.json.Value{ .float = rounded }, legacy_group.totals.cost);
        try t.expectEqual(.reported, legacy_group.totals.costBasis);
        if (example.beyond_ceiling) {
            try t.expect(group.totals.cost == .null);
            try t.expectEqual(.unknown, group.totals.costBasis);
        } else {
            try t.expectEqualDeep(legacy_group.totals.cost, group.totals.cost);
            try t.expectEqual(.reported, group.totals.costBasis);
        }
        try t.expectEqualDeep(legacy_group.byKind, group.byKind);
        try t.expectEqualDeep(legacy_group.totals.tokens, group.totals.tokens);
        try t.expectEqual(example.amounts.len, group.totals.costRecords);
        try t.expectEqual(example.amounts.len, group.totals.providerBilledRecords);
        try t.expect(group.totals.usageComplete);
    }

    const after = try stored.toJsonl(a);
    defer a.free(after);
    try t.expectEqualStrings(before, after);
    try t.expectEqualStrings(active, live.state().active_leaf.?);
    try t.expectEqualDeep(checkpoint, try live.checkpointActiveHistory());
    try t.expect(witness.calls == 0 and !stored.dirty and live.store.path == null);
}

test "SDK records copied price tiers only above the complete input thresholds" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a,
        \\[
        \\ {"content":"base edge","usage":{"input":13,"output":5,"cacheRead":3,"cacheWrite":4,"cacheWrite1h":2,"reasoning":2}},
        \\ {"content":"first tier","usage":{"input":14,"output":5,"cacheRead":3,"cacheWrite":4,"cacheWrite1h":2,"reasoning":2}},
        \\ {"content":"first tier edge","usage":{"input":33,"output":5,"cacheRead":3,"cacheWrite":4,"cacheWrite1h":2,"reasoning":2}},
        \\ {"content":"second tier","usage":{"input":34,"output":5,"cacheRead":3,"cacheWrite":4,"cacheWrite1h":2,"reasoning":2}}
        \\]
    );
    defer mock.deinit(a);
    var tiers = [_]ai.pricing.Tier{
        .{ .inputTokensAbove = 20, .input = 5, .output = 7, .cacheRead = 2, .cacheWrite = 8 },
        .{ .inputTokensAbove = 40, .input = 11, .output = 13, .cacheRead = 3, .cacheWrite = 17 },
    };
    var live = try createAgentSession(a, t.io, .{
        .client = mock.client(),
        .id = "sdk-price-thresholds",
        .cost = .{ .input = 2, .output = 4, .cacheRead = 1, .cacheWrite = 3, .tiers = &tiers },
    });
    defer live.deinit();
    tiers[0] = .{ .inputTokensAbove = 19, .input = 99, .output = 99, .cacheRead = 99, .cacheWrite = 99 };
    tiers[1].output = 99;

    const rows = [_]struct { label: []const u8, input: u64, total: u64, amounts: [5]f64 }{
        .{ .label = "base edge", .input = 13, .total = 25, .amounts = .{ 26, 20, 3, 14, 63 } },
        .{ .label = "first tier", .input = 14, .total = 26, .amounts = .{ 70, 35, 6, 36, 147 } },
        .{ .label = "first tier edge", .input = 33, .total = 45, .amounts = .{ 165, 35, 6, 36, 242 } },
        .{ .label = "second tier", .input = 34, .total = 46, .amounts = .{ 374, 65, 9, 78, 526 } },
    };
    for (rows) |row| {
        var turn = try live.prompt("fictional tier input", null);
        defer turn.deinit(a);
        try t.expectEqual(@as(usize, 1), turn.turns);
        try t.expectEqualStrings(row.label, turn.final_text);
    }

    var history = try live.getMessages(a);
    defer history.deinit();
    try t.expectEqual(rows.len * 2, history.entries.len);
    for (rows, 0..) |row, i| {
        const entry = history.entries[i * 2 + 1];
        try t.expectEqualStrings("assistant", entry.role);
        const usage = entry.usage orelse return error.MissingFixtureUsage;
        try t.expectEqual(row.input, usage.input);
        try t.expectEqual(row.total, usage.totalTokens);
        try t.expectEqual(@as(?u64, 2), usage.cacheWrite1h);
        try t.expectEqual(@as(?u64, 2), usage.reasoning);
        const cost = usage.cost orelse return error.MissingFixtureCost;
        try t.expect(!cost.totalFromProvider and cost.estimateSource == .local);
        for ([_]f64{ cost.input, cost.output, cost.cacheRead, cost.cacheWrite, cost.total }, row.amounts) |actual, micro_usd| {
            try t.expectApproxEqAbs(micro_usd / 1_000_000, actual, 1e-12);
        }
    }
    const stats = try live.stats();
    try t.expectEqual(@as(u64, 142), stats.tokens.total);
    try t.expect(stats.usageComplete);
    try t.expectEqual(rows.len, stats.usageRecords);
    try t.expectEqual(rows.len, stats.costRecords);
    try t.expectEqual(@as(usize, 0), stats.providerBilledRecords);
    try t.expectEqual(.estimated, stats.costBasis);
    try t.expect(stats.cost == .float);
    try t.expectApproxEqAbs(@as(f64, 978e-6), stats.cost.float, 1e-12);
    try t.expectEqual(rows.len, mock.index);
}

test "SDK distinguishes missing usage and price from typed zero and reported zero" {
    const t = std.testing;
    const a = t.allocator;
    var mock = try ai.mock.MockModel.loadFromJson(a,
        \\[
        \\ {"content":"explicit zero","usage":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"cacheWrite1h":0,"reasoning":0,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0,"totalFromProvider":true}}},
        \\ {"content":"reported zero on use","usage":{"input":2,"output":1,"cost":{"input":0,"output":0,"cacheRead":0,"cacheWrite":0,"total":0,"totalFromProvider":true}}},
        \\ {"content":"missing usage"},
        \\ {"content":"incomplete usage","usage":{"input":5}},
        \\ {"content":"unknown cache price","usage":{"input":5,"output":2,"cacheRead":3}},
        \\ {"content":"unpriced image output","usage":{"input":1,"output":3,"imageOutput":2}}
        \\]
    );
    defer mock.deinit(a);
    var live = try createAgentSession(a, t.io, .{
        .client = mock.client(),
        .id = "sdk-price-provenance",
        .cost = .{ .input = 2, .output = 3 },
    });
    defer live.deinit();

    {
        var turn = try live.prompt("fictional zero receipt", null);
        defer turn.deinit(a);
        const zero = try live.usageEvidence();
        try t.expectEqualDeep(UsageEvidenceReading{ .source = .observed, .tokens = 0 }, zero.input.subtotal);
        try t.expectEqualDeep(zero.input.subtotal, zero.output.subtotal);
        try t.expectEqualDeep(zero.input.subtotal, zero.reasoning.subtotal);
        try t.expectEqualDeep(zero.input.subtotal, zero.cache_write_1h.subtotal);
        try t.expect(zero.input.complete and zero.output.complete and zero.reasoning.complete and zero.cache_write_1h.complete);
        try t.expectEqualDeep(UsageEvidenceReading{}, zero.cache_read.subtotal);
        try t.expectEqual(@as(usize, 1), zero.cache_read.ambiguous_zero_entries);
        try t.expect(!zero.cache_read.complete);

        const stats = try live.stats();
        try t.expect(stats.usageComplete);
        try t.expectEqual(@as(usize, 1), stats.costRecords);
        try t.expectEqual(@as(usize, 1), stats.providerBilledRecords);
        try t.expectEqual(.reported, stats.costBasis);
        try t.expect(stats.cost == .float);
        try t.expectEqual(@as(f64, 0), stats.cost.float);
    }
    for (1..6) |_| {
        var turn = try live.prompt("fictional mixed receipt", null);
        defer turn.deinit(a);
    }

    var history = try live.getMessages(a);
    defer history.deinit();
    try t.expectEqual(@as(usize, 12), history.entries.len);
    const reported = history.entries[3].usage orelse return error.MissingFixtureUsage;
    try t.expectEqual(@as(u64, 2), reported.input);
    const charge = reported.cost orelse return error.MissingFixtureCost;
    try t.expect(charge.totalFromProvider and charge.estimateSource == null);
    try t.expectEqual(@as(f64, 0), charge.total);
    try t.expect(history.entries[5].usage == null and history.entries[7].usage == null);
    const cache = history.entries[9].usage orelse return error.MissingFixtureUsage;
    const image = history.entries[11].usage orelse return error.MissingFixtureUsage;
    try t.expect(cache.cacheRead == 3 and cache.cost == null);
    try t.expect(image.imageOutput == 2 and image.cost == null);

    const evidence = try live.usageEvidence();
    try t.expectEqual(@as(usize, 6), evidence.eligible_entries);
    try t.expectEqual(@as(usize, 4), evidence.usage_entries);
    try t.expectEqualDeep(UsageEvidenceReading{ .source = .observed, .tokens = 8 }, evidence.input.subtotal);
    try t.expectEqualDeep(UsageEvidenceReading{ .source = .observed, .tokens = 6 }, evidence.output.subtotal);
    try t.expect(!evidence.input.complete and !evidence.output.complete);
    try t.expectEqualDeep(UsageEvidenceReading{ .source = .observed, .tokens = 0 }, evidence.reasoning.subtotal);
    try t.expectEqual(@as(usize, 1), evidence.reasoning.observed_entries);
    try t.expectEqualDeep(UsageEvidenceReading{ .source = .observed, .tokens = 3 }, evidence.cache_read.subtotal);
    try t.expectEqual(@as(usize, 3), evidence.cache_read.ambiguous_zero_entries);
    const stats = try live.stats();
    try t.expectEqual(@as(u64, 17), stats.tokens.total);
    try t.expectEqual(@as(usize, 4), stats.usageRecords);
    try t.expectEqual(@as(usize, 2), stats.costRecords);
    try t.expectEqual(@as(usize, 2), stats.providerBilledRecords);
    try t.expect(!stats.usageComplete and stats.cost == .null and stats.costBasis == .unknown);
    try t.expectEqual(@as(usize, 6), mock.index);
}

test "SDK reopens and switches recorded prices without repricing or duplicating branches" {
    const t = std.testing;
    const a = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const directory = buf[0..try tmp.dir.realPath(io, &buf)];
    const id = "sdk-price-branches";
    var scripted = try ai.mock.MockModel.loadFromJson(a,
        \\[
        \\ {"content":"priced","usage":{"input":6,"output":4},"expect":{"message_count":2,"roles":["system","user"],"tools":[]}},
        \\ {"content":"unpriced","usage":{"input":9,"output":1},"expect":{"message_count":2,"roles":["system","user"],"tools":[]}}
        \\]
    );
    defer scripted.deinit(a);
    const retained = blk: {
        var live = try createAgentSession(a, io, .{
            .client = scripted.client(),
            .directory = directory,
            .id = id,
            .provider = "fixture-a",
            .api = "mock",
            .model = "same-name",
            .cost = .{ .input = 2, .output = 3 },
        });
        defer live.deinit();
        var first = try live.prompt("first branch", null);
        defer first.deinit(a);
        var first_path = try live.getMessages(a);
        defer first_path.deinit();
        try t.expectEqual(@as(usize, 2), first_path.entries.len);
        const original = first_path.entries[1].usage.?.cost.?;
        try t.expectApproxEqAbs(@as(f64, 24e-6), original.total, 1e-12);
        var root = try live.navigateTree(a, first_path.entries[0].id);
        defer root.deinit();
        try t.expect(root.new_leaf == null);
        try t.expectEqualStrings("first branch", root.editor_text.?);
        try t.expectEqual(@as(usize, 0), (try live.activeUsageEvidence()).eligible_entries);
        try t.expectEqual(@as(usize, 1), (try live.usageEvidence()).usage_entries);
        try live.setModel(.{ .client = scripted.client(), .provider = "fixture-b", .api = "mock", .model = "same-name" });
        var second = try live.prompt("second branch", null);
        defer second.deinit(a);
        try t.expectEqualStrings("unpriced", second.final_text);
        try t.expectEqual(@as(?u64, 9), (try live.activeUsageEvidence()).input.subtotal.tokens);
        try t.expectEqual(@as(usize, 2), scripted.index);
        break :blk try live.usageEvidence();
    };
    try t.expectEqual(@as(usize, 2), retained.eligible_entries);
    try t.expectEqual(@as(usize, 2), retained.usage_entries);
    try t.expectEqual(@as(?u64, 15), retained.input.subtotal.tokens);
    try t.expectEqual(@as(?u64, 5), retained.output.subtotal.tokens);

    var unused = try ai.mock.MockModel.loadFromJson(a,
        \\[{"content":"unexpected model invocation"}]
    );
    defer unused.deinit(a);
    var reopened = try createAgentSession(a, io, .{
        .client = unused.client(),
        .directory = directory,
        .id = id,
        .provider = "fixture-b",
        .api = "mock",
        .model = "same-name",
        .cost = .{ .input = 100, .output = 200 },
    });
    defer reopened.deinit();
    try t.expectEqualDeep(retained, try reopened.usageEvidence());
    const recent = try reopened.activeUsageEvidence();
    try t.expectEqual(@as(usize, 1), recent.eligible_entries);
    try t.expectEqual(@as(?u64, 9), recent.input.subtotal.tokens);
    try t.expectEqual(@as(?u64, 1), recent.output.subtotal.tokens);
    try reopened.setModel(.{
        .client = unused.client(),
        .provider = "fixture-a",
        .api = "mock",
        .model = "same-name",
        .cost = .{ .input = 700, .output = 800 },
    });
    try reopened.switchSession(id);
    try t.expectEqualDeep(recent, try reopened.activeUsageEvidence());

    var history = try reopened.getEntries(a);
    defer history.deinit();
    try t.expectEqual(@as(usize, 4), history.entries.len);
    try t.expectEqualStrings("fixture-a", history.entries[1].provider.?);
    try t.expectEqualStrings("fixture-b", history.entries[3].provider.?);
    try t.expectEqualStrings("same-name", history.entries[1].model.?);
    try t.expectEqualStrings("same-name", history.entries[3].model.?);
    const original = history.entries[1].usage.?.cost.?;
    try t.expect(!original.totalFromProvider and original.estimateSource == .local);
    try t.expectApproxEqAbs(@as(f64, 24e-6), original.total, 1e-12);
    try t.expect(history.entries[3].usage.?.cost == null);
    try reopened.selectLeaf(history.entries[1].id);
    const selected = try reopened.activeUsageEvidence();
    try t.expectEqual(@as(usize, 1), selected.eligible_entries);
    try t.expectEqual(@as(?u64, 6), selected.input.subtotal.tokens);
    try t.expectEqual(@as(?u64, 4), selected.output.subtotal.tokens);
    try t.expectEqualDeep(retained, try reopened.usageEvidence());

    const stats = try reopened.stats();
    try t.expectEqual(@as(usize, 2), stats.assistantMessages);
    try t.expectEqual(@as(u64, 20), stats.tokens.total);
    try t.expectEqual(@as(usize, 2), stats.usageRecords);
    try t.expectEqual(@as(usize, 1), stats.costRecords);
    try t.expectEqual(@as(usize, 0), stats.providerBilledRecords);
    try t.expect(stats.usageComplete and stats.cost == .null and stats.costBasis == .unknown);
    var groups = try reopened.modelStats(a);
    defer groups.deinit();
    try t.expectEqual(@as(usize, 2), groups.groups.len);
    for (groups.groups, [_][]const u8{ "fixture-a", "fixture-b" }) |group, name| {
        try t.expectEqualStrings(name, group.provider.?);
        try t.expectEqualStrings("mock", group.api.?);
        try t.expectEqualStrings("same-name", group.model.?);
        try t.expectEqual(@as(usize, 1), group.totals.usageRecords);
    }
    const priced = groups.groups[0].totals;
    const unpriced = groups.groups[1].totals;
    try t.expect(priced.cost == .float and priced.costBasis == .estimated and priced.costRecords == 1);
    try t.expectApproxEqAbs(@as(f64, 24e-6), priced.cost.float, 1e-12);
    try t.expect(unpriced.cost == .null and unpriced.costBasis == .unknown and unpriced.costRecords == 0);
    try t.expectEqual(@as(usize, 0), unused.index);
    try t.expectEqual(@as(usize, 2), scripted.index);
}

test "SDK native session preflight pairs exact v2 interest with an explicit callback" {
    const t = std.testing;
    const a = t.allocator;
    const PreflightManifestWitness = struct {
        starts: usize = 0,
        stops: usize = 0,
        calls: usize = 0,

        fn receive(raw: ?*anyopaque, event: NativeLifecycleEvent) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            switch (event.kind) {
                .session_start => self.starts += 1,
                .shutdown => self.stops += 1,
            }
        }

        fn before(raw: ?*anyopaque, _: NativeSessionOperation) NativeSessionDecision {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.calls += 1;
            return .refuse;
        }
    };
    const literal = "{\"id\":\"preflight.fixture\",\"version\":2,\"capabilities\":[\"lifecycle\",\"session-preflight\"]}";
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var witness: PreflightManifestWitness = .{};
    var options: Options = .{
        .client = mock.client(),
        .native_extension = .{
            .id = "preflight.fixture",
            .manifest = literal,
            .context = &witness,
            .receive = PreflightManifestWitness.receive,
        },
    };
    try t.expectError(error.NativeExtensionNotAuthorized, createAgentSession(a, t.io, options));
    options.native_extension.?.before_session_transition = PreflightManifestWitness.before;
    options.native_extension.?.manifest = "{\"id\":\"preflight.fixture\",\"version\":1,\"capability\":\"lifecycle\"}";
    try t.expectError(error.NativeExtensionNotAuthorized, createAgentSession(a, t.io, options));
    options.native_extension.?.manifest = "{\"id\":\"preflight.fixture\",\"version\":2,\"capabilities\":[\"lifecycle\"]}";
    try t.expectError(error.NativeExtensionNotAuthorized, createAgentSession(a, t.io, options));
    options.native_extension.?.manifest = "{\"id\":\"preflight.fixture\",\"version\":2,\"capabilities\":[\"session-preflight\"]}";
    try t.expectError(error.NativeExtensionNotAuthorized, createAgentSession(a, t.io, options));
    options.native_extension.?.manifest = "{\"id\":\"preflight.fixture\",\"version\":2,\"capabilities\":[\"lifecycle\",\"session-Preflight\"]}";
    try t.expectError(error.NativeExtensionNotAuthorized, createAgentSession(a, t.io, options));
    options.native_extension.?.manifest = "{\"id\":\"preflight.fixture\",\"version\":2,\"capabilities\":[\"lifecycle\",\"session-preflight\",\"session-preflight\"]}";
    try t.expectError(error.InvalidNativeExtensionManifest, createAgentSession(a, t.io, options));
    options.native_extension.?.manifest = "{\"id\":\"preflight.fixture\",\"version\":2,\"capabilities\":[\"lifecycle\",\"prompt-outcomes\",\"prompt-activity\",\"session-transitions\",\"read-execution\",\"unknown\"]}";
    try t.expectError(error.InvalidNativeExtensionManifest, createAgentSession(a, t.io, options));
    try t.expectEqualDeep(PreflightManifestWitness{}, witness);

    options.native_extension.?.manifest = literal;
    {
        var owner = try createAgentSession(a, t.io, options);
        defer owner.deinit();
        try t.expectEqualDeep(PreflightManifestWitness{ .starts = 1 }, witness);
        try t.expect(try owner.detachNativeExtension());
        try t.expect(!(try owner.detachNativeExtension()));
    }
    try t.expectEqualDeep(PreflightManifestWitness{ .starts = 1, .stops = 1 }, witness);
    try t.expectEqual(@as(usize, 0), mock.index);
}

test "SDK native session preflight vetoes only validated fork and changed tree commits without admitting work" {
    const t = std.testing;
    const a = t.allocator;
    const Mark = enum { before_fork, before_tree, forked, tree_moved, cloned };
    const NativePreflightWitness = struct {
        owner: *AgentSession = undefined,
        trace: [16]Mark = undefined,
        count: usize = 0,
        decision: NativeSessionDecision = .refuse,
        leaf: ?[]const u8 = null,
        stamp: ?HistorySelectionStamp = null,
        clean: bool = true,

        fn receive(_: ?*anyopaque, _: NativeLifecycleEvent) void {}

        fn mark(self: *@This(), event: Mark) void {
            if (self.count == self.trace.len) {
                self.clean = false;
                return;
            }
            self.trace[self.count] = event;
            self.count += 1;
        }

        fn before(raw: ?*anyopaque, operation: NativeSessionOperation) NativeSessionDecision {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            const owner = self.owner;
            self.mark(switch (operation) {
                .fork => .before_fork,
                .tree => .before_tree,
            });
            if (!owner.running or owner.queue.busy() or owner.pending() != 0 or
                owner.history_selection_stamp != self.stamp or
                !TreeNavigation.sameOptionalText(owner.store.session.lastEntryId(), self.leaf))
            {
                self.clean = false;
                return .refuse;
            }
            t.expectError(error.AgentBusy, owner.copyBranch(.{ .inclusive_entry = "m1" })) catch {
                self.clean = false;
            };
            t.expectError(error.AgentBusy, owner.detachNativeExtension()) catch {
                self.clean = false;
            };
            t.expectError(error.AgentBusy, owner.clearQueue()) catch {
                self.clean = false;
            };
            t.expectError(error.TurnAlreadyFinished, owner.followUp("not admitted")) catch {
                self.clean = false;
            };
            if (owner.abort()) self.clean = false;
            if (owner.prompt("not started", null)) |value| {
                var unexpected = value;
                unexpected.deinit(owner.gpa);
                self.clean = false;
            } else |reason| {
                if (reason != error.AgentBusy) self.clean = false;
            }
            return self.decision;
        }

        fn after(raw: ?*anyopaque, change: NativeSessionChange) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (self.owner.history_selection_stamp != null or !self.owner.running) self.clean = false;
            self.mark(switch (change) {
                .forked => .forked,
                .tree_moved => .tree_moved,
                .cloned => .cloned,
                else => {
                    self.clean = false;
                    return;
                },
            });
        }
    };
    var mock = try ai.mock.MockModel.loadFromJson(a, "[]");
    defer mock.deinit(a);
    var witness: NativePreflightWitness = .{};
    var owner = try createAgentSession(a, t.io, .{
        .client = mock.client(),
        .native_extension = .{
            .id = "preflight.fixture",
            .manifest = "{\"id\":\"preflight.fixture\",\"version\":2,\"capabilities\":[\"lifecycle\",\"session-preflight\",\"session-transitions\"]}",
            .context = &witness,
            .receive = NativePreflightWitness.receive,
            .observe_session = NativePreflightWitness.after,
            .before_session_transition = NativePreflightWitness.before,
        },
    });
    defer owner.deinit();
    witness.owner = &owner;
    const stored = &owner.store.session;
    _ = try stored.appendMessage(null, "user", "shared fixture", null, null);
    _ = try stored.appendMessage("m1", "assistant", "left fixture", null, null);
    _ = try stored.appendMessage("m1", "assistant", "right fixture", null, null);
    _ = try stored.appendMessage("m2", "user", "local fixture draft", null, null);
    // The old low-level selectLeaf is deliberately not the planned tree hook.
    try owner.selectLeaf("m2");
    try t.expectEqualSlices(Mark, &.{.tree_moved}, witness.trace[0..witness.count]);
    witness.count = 0;
    witness.leaf = "m2";
    const initial = try owner.checkpointActiveHistory();
    witness.stamp = initial.stamp;

    try t.expectError(error.UnknownEntry, owner.forkBefore(a, "missing"));
    try t.expectError(error.NotUserMessage, owner.forkBefore(a, "m2"));
    try t.expectError(error.UnknownEntry, owner.copyBranch(.{ .inclusive_entry = "missing" }));
    try t.expectError(error.UnknownEntry, owner.navigateTree(a, "missing"));
    var preview = try owner.previewTreeNavigation(a, "m3");
    defer preview.deinit();
    var prepared = try owner.prepareTreeNavigation(a, "m3");
    defer prepared.deinit();
    try t.expect(preview.matchesReview(&prepared.preview));
    var unchanged = try owner.prepareTreeNavigation(a, "m2");
    defer unchanged.deinit();
    try owner.commitPreparedTreeNavigation(&unchanged);
    {
        var same_leaf_draft = try owner.navigateTree(a, "m4");
        defer same_leaf_draft.deinit();
        try t.expectEqualStrings("local fixture draft", same_leaf_draft.editor_text.?);
        try t.expectEqualStrings("m2", same_leaf_draft.new_leaf.?);
    }
    {
        const destination = prepared.preview.new_leaf;
        prepared.preview.new_leaf = "m1";
        defer prepared.preview.new_leaf = destination;
        try t.expectError(error.StalePreparedTreeNavigation, owner.commitPreparedTreeNavigation(&prepared));
    }
    {
        owner.running = true;
        defer owner.running = false;
        try t.expectError(error.AgentBusy, owner.commitPreparedTreeNavigation(&prepared));
    }
    {
        owner.queue.begin(2);
        defer owner.queue.finish();
        try t.expectError(error.AgentBusy, owner.commitPreparedTreeNavigation(&prepared));
        try owner.followUp("owned pending fixture");
    }
    try t.expectError(error.PendingMessages, owner.forkBefore(a, "m4"));
    try t.expectError(error.PendingMessages, owner.commitPreparedTreeNavigation(&prepared));
    try owner.clearQueue();
    try t.expectEqual(@as(usize, 0), witness.count);

    const original = try stored.toJsonl(a);
    defer a.free(original);
    const original_dirty = stored.dirty;
    const idle_queue = owner.inspectPendingQueue(null).?;
    var refuse_copy = t.FailingAllocator.init(a, .{ .fail_index = 0 });
    try t.expectError(error.NativeSessionTransitionRefused, owner.forkBefore(refuse_copy.allocator(), "m4"));
    try t.expect(!refuse_copy.has_induced_failure);
    try t.expectError(error.NativeSessionTransitionRefused, owner.copyBranch(.{ .inclusive_entry = "m2" }));
    // The direct root move would otherwise return an editable user draft.
    try t.expectError(error.NativeSessionTransitionRefused, owner.navigateTree(a, "m1"));
    try t.expectError(error.NativeSessionTransitionRefused, owner.commitPreparedTreeNavigation(&prepared));
    try t.expectEqualSlices(Mark, &.{ .before_fork, .before_fork, .before_tree, .before_tree }, witness.trace[0..witness.count]);

    // A permit is not a success marker: the old caller allocation can fail.
    witness.decision = .permit;
    try t.expectError(error.OutOfMemory, owner.forkBefore(refuse_copy.allocator(), "m4"));
    try t.expect(refuse_copy.has_induced_failure);
    const after_refusal = try stored.toJsonl(a);
    defer a.free(after_refusal);
    try t.expectEqualStrings(original, after_refusal);
    try t.expectEqual(original_dirty, stored.dirty);
    try t.expectEqualDeep(initial, try owner.checkpointActiveHistory());
    try t.expectEqualDeep(idle_queue, owner.inspectPendingQueue(null).?);
    try t.expect(!owner.running and !owner.queue.busy());

    try owner.commitPreparedTreeNavigation(&prepared);
    try t.expectEqualStrings("m3", owner.store.session.lastEntryId().?);
    try t.expectError(error.StalePreparedTreeNavigation, owner.commitPreparedTreeNavigation(&prepared));

    witness.leaf = "m3";
    witness.stamp = (try owner.checkpointActiveHistory()).stamp;
    {
        var to_root = try owner.navigateTree(a, "m1");
        defer to_root.deinit();
        try t.expect(to_root.new_leaf == null and owner.store.session.lastEntryId() == null);
        try t.expectEqualStrings("shared fixture", to_root.editor_text.?);
        try t.expectEqual(@as(usize, 4), try owner.getEntryCount());
    }
    witness.leaf = null;
    witness.stamp = (try owner.checkpointActiveHistory()).stamp;
    const draft = try owner.forkBefore(a, "m4");
    defer a.free(draft);
    try t.expectEqualStrings("local fixture draft", draft);
    try t.expectEqualStrings("m2", owner.store.session.lastEntryId().?);
    try t.expectEqual(@as(usize, 2), try owner.getEntryCount());

    witness.leaf = "m2";
    witness.stamp = (try owner.checkpointActiveHistory()).stamp;
    try owner.copyBranch(.{ .inclusive_entry = "m1" });
    try t.expectEqualStrings("m1", owner.store.session.lastEntryId().?);
    witness.decision = .refuse;
    try owner.cloneSession();
    try owner.copyBranch(.active);
    try owner.copyBranch(.empty_root);
    try t.expect(owner.store.session.lastEntryId() == null);
    try t.expectEqualSlices(Mark, &.{
        .before_fork,
        .before_fork,
        .before_tree,
        .before_tree,
        .before_fork, // Permitted, then caller allocation failed.
        .before_tree,
        .tree_moved,
        .before_tree,
        .tree_moved,
        .before_fork,
        .forked,
        .before_fork,
        .forked,
        .cloned,
        .cloned,
        .forked,
    }, witness.trace[0..witness.count]);
    try t.expect(witness.clean and !owner.running and !owner.queue.busy() and owner.store.path == null);
    try t.expectEqualDeep(idle_queue, owner.inspectPendingQueue(null).?);
    try t.expectEqual(@as(usize, 0), mock.index);
}

test "SDK clipped branch pages share their last owned parent as the continuation" {
    const t = std.testing;
    const a = t.allocator;
    var by_rows: BranchLinkPage = undefined;
    var by_identifier_bytes: BranchLinkPage = undefined;
    var retained_id: []u8 = undefined;
    var logical_limit: usize = undefined;
    {
        var stored = try agent.session.Session.init(a, "branch-page-owned-links", ".");
        defer stored.deinit();
        const root_id = try stored.appendMessage(null, "user", "first", null, null);
        const parent_id = try stored.appendMessage(root_id, "assistant", "second", null, null);
        const middle_id = try stored.appendMessage(parent_id, "user", "third", null, null);
        const leaf_id = try stored.appendMessage(middle_id, "assistant", "fourth", null, null);
        retained_id = try a.dupe(u8, parent_id);
        errdefer a.free(retained_id);

        by_rows = try BranchLinkPage.snapshot(a, &stored, .{ .entry = leaf_id }, .{
            .max_rows = 2,
            .max_identifier_bytes = BranchLinkPage.maximum_identifier_bytes,
        });
        errdefer by_rows.deinit();
        logical_limit = leaf_id.len + 2 * middle_id.len + 2 * parent_id.len;
        by_identifier_bytes = try BranchLinkPage.snapshot(a, &stored, .{ .entry = leaf_id }, .{
            .max_rows = 4,
            .max_identifier_bytes = logical_limit,
        });
    }
    defer a.free(retained_id);
    defer by_rows.deinit();
    defer by_identifier_bytes.deinit();

    try t.expectEqual(.row_limit, by_rows.completion);
    try t.expectEqual(.identifier_byte_limit, by_identifier_bytes.completion);
    for ([_]*const BranchLinkPage{ &by_rows, &by_identifier_bytes }) |page| {
        try t.expectEqual(@as(usize, 2), page.links.len);
        try t.expectEqualStrings(page.links[1].id, page.links[0].parent_id.?);
        try t.expectEqualStrings(retained_id, page.next_entry_id.?);
        try t.expectEqualStrings(retained_id, page.links[1].parent_id.?);
        try t.expect(page.next_entry_id.?.ptr == page.links[1].parent_id.?.ptr);
    }

    var logical_bytes = by_identifier_bytes.next_entry_id.?.len;
    for (by_identifier_bytes.links) |link| {
        logical_bytes += link.id.len + link.parent_id.?.len;
    }
    try t.expectEqual(logical_limit, logical_bytes);
}
