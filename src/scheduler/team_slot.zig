//! Ordered fold results and their per-lane completion epoch.
const std = @import("std");

pub const Slot = struct {
    pub const Result = struct {
        bytes: [32]u8 align(16) = undefined,
    };

    epoch: std.atomic.Value(u32) align(std.atomic.cache_line) = .init(0),
    result: Result = .{},
};
