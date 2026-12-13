//! Only built by the optional test-grapheme-parity step.
test "8192 deterministic mixed strings agree with Intl.Segmenter" {
    try @import("grapheme.zig").verifyFixtures(@embedFile("intl-cases"), 8192);
}
