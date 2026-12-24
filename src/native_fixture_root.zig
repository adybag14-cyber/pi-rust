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
pub const fixture_summary_attempt = @import("agent/summary_attempt.zig");
pub const fixture_summary_control = @import("agent/summary_provider.zig").AttemptControl;
pub const fixture_summary_capture = @import("agent/summary_receipt.zig").Capture;
pub const fixture_summary_receipt = @import("agent/summary_receipt.zig").Receipt;
pub const fixture_summary_observation = @import("agent/summary_model.zig").Observation;
pub const fixture_summary_confirmation = @import("coding_agent/summary_confirmation.zig");
pub const fixture_summary_dedicated = @import("agent/summary_dedicated.zig");

comptime {
    const Affirmed = @typeInfo(@typeInfo(@TypeOf(fixture_summary_confirmation.Confirmation.affirm)).@"fn".return_type.?).error_union.payload;
    if (Affirmed != fixture_summary_attempt.OneShot or Affirmed == fixture_summary_attempt.Factory)
        @compileError("native confirmation must use the distinct canonical one-shot capability");
    if (@FieldType(fixture_summary_adapter, "client") != ai.ModelClient)
        @compileError("native fixture adapter must use the canonical client type");
    const Decoded = @typeInfo(@typeInfo(@TypeOf(fixture_summary_decoder.decode)).@"fn".return_type.?).error_union.payload;
    if (Decoded != ai.ModelResponse)
        @compileError("native fixture decoder must use the canonical response type");
    const ContextProvider = @typeInfo(@FieldType(coding_agent.slash.SlashContext, "branch_summary_provider")).optional.child;
    if (@typeInfo(@TypeOf(fixture_summary_adapter.provider)).@"fn".return_type.? != ContextProvider)
        @compileError("native fixture adapter must use the canonical picker provider type");
    if (@typeInfo(@FieldType(coding_agent.slash.SlashContext, "branch_summary_factory")).optional.child != fixture_summary_attempt.Factory)
        @compileError("native fixture must use the canonical summary attempt factory");
    if (@typeInfo(@typeInfo(@FieldType(fixture_summary_attempt.Factory, "open")).pointer.child).@"fn".params[3].type.? != *fixture_summary_control)
        @compileError("native fixture must use the canonical attempt control");
}
