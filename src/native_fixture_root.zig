//! Host-native fixture module only. Shipped library and executable roots
//! remain unchanged; fixture aliases share the canonical module identities.
const root = @import("root.zig");
pub const sdk = root.sdk;
pub const sdk_inspection = root.sdk_inspection;
pub const config = root.config;
pub const ai = root.ai;
pub const agent = root.agent;
pub const tui = root.tui;
pub const coding_agent = root.coding_agent;
pub const version = root.version;
pub const name = root.name;
pub const identity = root.identity;

pub const fixture_summary_decoder = @import("agent/summary_decode.zig").Decoder;
pub const fixture_summary_adapter = @import("agent/summary_model.zig").Adapter;

comptime {
    if (@FieldType(fixture_summary_adapter, "client") != ai.ModelClient)
        @compileError("native fixture adapter must use the canonical client type");
    const Decoded = @typeInfo(@typeInfo(@TypeOf(fixture_summary_decoder.decode)).@"fn".return_type.?).error_union.payload;
    if (Decoded != ai.ModelResponse)
        @compileError("native fixture decoder must use the canonical response type");
    const ContextProvider = @typeInfo(@FieldType(coding_agent.slash.SlashContext, "branch_summary_provider")).optional.child;
    if (@typeInfo(@TypeOf(fixture_summary_adapter.provider)).@"fn".return_type.? != ContextProvider)
        @compileError("native fixture adapter must use the canonical picker provider type");
}
