//! Frame timing samples, collected by the renderer for the inspector
//! and for logging.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// Timing of one drawn frame whose terminal content changed.
pub const Sample = struct {
    /// When the frame finished drawing.
    end: std.Io.Timestamp,

    /// CPU time spent updating the frame from terminal state, in ns.
    update_ns: u64,

    /// CPU time spent drawing and presenting the frame, in ns.
    draw_ns: u64,

    /// Time from the first pty output shown in this frame being
    /// processed to the frame being drawn, in ns. Null if the frame
    /// changed for another reason (resize, scrolling, selection...).
    latency_ns: ?u64,
};

/// A fixed-capacity ring of the most recent samples.
pub fn Ring(comptime capacity: usize) type {
    return struct {
        const Self = @This();

        buf: [capacity]Sample = undefined,

        /// The number of valid samples, at most `capacity`.
        len: usize = 0,

        /// The slot that the next sample is written to.
        next: usize = 0,

        /// Samples pushed since the last clear, including overwritten ones.
        total: u64 = 0,

        pub fn push(self: *Self, sample: Sample) void {
            self.buf[self.next] = sample;
            self.next = (self.next + 1) % capacity;
            self.len = @min(self.len + 1, capacity);
            self.total += 1;
        }

        /// The i-th most recent sample, 0 being the newest.
        pub fn get(self: *const Self, i: usize) Sample {
            std.debug.assert(i < self.len);
            return self.buf[(self.next + capacity - 1 - i) % capacity];
        }

        pub fn clear(self: *Self) void {
            self.* = .{};
        }
    };
}

/// Nanoseconds from `from` to `to`, clamped to zero.
pub fn elapsedNs(from: std.Io.Timestamp, to: std.Io.Timestamp) u64 {
    return @intCast(@max(0, from.durationTo(to).nanoseconds));
}

/// A distribution of times, in milliseconds.
pub const Dist = struct {
    p50: f64,
    p90: f64,
    max: f64,
};

/// Percentiles over a set of samples.
pub const Summary = struct {
    frames: usize,

    /// Seconds from the first to the last sample.
    span: f64,

    /// Frames per second over `span`, null for fewer than two samples.
    /// Idle time between frames counts, so this is the frame rate
    /// only while frames are produced continuously.
    fps: ?f64,

    update: Dist,
    draw: Dist,

    /// Null if no sample has a latency.
    latency: ?Dist,

    /// One line, e.g. for logging.
    pub fn format(self: Summary, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("frames={d} span={d:.2}s", .{ self.frames, self.span });
        if (self.fps) |fps| try w.print(" fps={d:.1}", .{fps});
        try w.print(" update={d:.2}/{d:.2}/{d:.2}", .{ self.update.p50, self.update.p90, self.update.max });
        try w.print(" draw={d:.2}/{d:.2}/{d:.2}", .{ self.draw.p50, self.draw.p90, self.draw.max });
        if (self.latency) |l| try w.print(" latency={d:.2}/{d:.2}/{d:.2}", .{ l.p50, l.p90, l.max });
        try w.writeAll(" (ms p50/p90/max)");
    }
};

/// Summarize `samples`, which must be in order and not empty. `scratch`
/// must hold at least `samples.len` values.
pub fn summarize(samples: []const Sample, scratch: []f64) Summary {
    std.debug.assert(samples.len > 0 and scratch.len >= samples.len);
    const span: f64 = @as(f64, @floatFromInt(
        elapsedNs(samples[0].end, samples[samples.len - 1].end),
    )) / std.time.ns_per_s;
    return .{
        .frames = samples.len,
        .span = span,
        .fps = if (samples.len < 2 or span == 0) null else @as(f64, @floatFromInt(samples.len - 1)) / span,
        .update = dist(samples, scratch, .update_ns).?,
        .draw = dist(samples, scratch, .draw_ns).?,
        .latency = dist(samples, scratch, .latency_ns),
    };
}

fn dist(samples: []const Sample, scratch: []f64, comptime field: std.meta.FieldEnum(Sample)) ?Dist {
    var n: usize = 0;
    for (samples) |s| {
        const v: ?u64 = @field(s, @tagName(field));
        if (v) |ns| {
            scratch[n] = @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
            n += 1;
        }
    }
    if (n == 0) return null;
    const values = scratch[0..n];
    std.mem.sort(f64, values, {}, std.sort.asc(f64));
    return .{
        .p50 = values[(n - 1) / 2],
        .p90 = values[(n - 1) * 9 / 10],
        .max = values[n - 1],
    };
}

/// How many of the most recent samples to keep for summaries.
pub const history = 32768;

/// Logs frame stats, for benchmarking: a summary of the last `history`
/// samples when the renderer is deinitialized and, if
/// GHOSTTY_FRAME_STATS is set, one every N seconds of activity, N
/// being its value.
pub const Log = struct {
    const log = std.log.scoped(.frame_stats);

    /// The most recent samples, at most `history`. Grows until full,
    /// then `next` is overwritten.
    samples: std.ArrayList(Sample) = .empty,
    next: usize = 0,

    /// Samples pushed, including overwritten ones.
    total: u64 = 0,

    /// When the first sample was drawn.
    first: ?std.Io.Timestamp = null,

    /// Seconds per logged window, null for none.
    interval: ?f64 = null,

    /// `total` and the sample's end when the current window began.
    window_start: u64 = 0,
    window_time: ?std.Io.Timestamp = null,

    /// A log for the GHOSTTY_FRAME_STATS value `env`.
    pub fn init(env: ?[]const u8) Log {
        const v = env orelse return .{};
        if (v.len == 0) return .{};
        const interval = std.fmt.parseFloat(f64, v) catch return invalid(v);
        if (interval == 0) return .{};
        if (!(interval > 0) or std.math.isInf(interval)) return invalid(v);
        return .{ .interval = interval };
    }

    fn invalid(v: []const u8) Log {
        log.warn("invalid GHOSTTY_FRAME_STATS={s}, expected seconds", .{v});
        return .{};
    }

    pub fn push(self: *Log, alloc: Allocator, sample: Sample) void {
        if (self.first == null) self.first = sample.end;
        if (self.interval) |interval| {
            if (self.window_time) |t| {
                if (@as(f64, @floatFromInt(elapsedNs(t, sample.end))) >=
                    interval * std.time.ns_per_s) self.logWindow(alloc);
            }
            if (self.window_time == null) {
                self.window_start = self.total;
                self.window_time = sample.end;
            }
        }

        if (self.samples.items.len < history) {
            self.samples.append(alloc, sample) catch return;
        } else {
            self.samples.items[self.next] = sample;
        }
        self.next = (self.next + 1) % history;
        self.total += 1;
    }

    pub fn deinit(self: *Log, alloc: Allocator) void {
        if (self.window_time != null) self.logWindow(alloc);

        const len = self.samples.items.len;
        if (len > 0 and len < self.total) {
            // Only the most recent samples are kept: say which.
            var buf: [64]u8 = undefined;
            const from = elapsedNs(self.first.?, self.get(len - 1).end);
            const label = std.fmt.bufPrint(&buf, "total (last {d} of {d}, from {d:.2}s)", .{
                len,
                self.total,
                @as(f64, @floatFromInt(from)) / std.time.ns_per_s,
            }) catch "total";
            self.logRecent(alloc, label, len);
        } else {
            self.logRecent(alloc, "total", len);
        }
        self.samples.deinit(alloc);
    }

    fn logWindow(self: *Log, alloc: Allocator) void {
        var buf: [32]u8 = undefined;
        const label = std.fmt.bufPrint(&buf, "{d}s", .{self.interval.?}) catch "window";
        self.logRecent(alloc, label, self.total - self.window_start);
        self.window_time = null;
    }

    /// The i-th most recent sample, 0 being the newest.
    fn get(self: *const Log, i: usize) Sample {
        const len = self.samples.items.len;
        std.debug.assert(i < len);
        // While growing, next == len, so this indexes from the end.
        return self.samples.items[(self.next + len - 1 - i) % len];
    }

    /// Logs a summary of the `n` most recent samples, as many as are kept.
    fn logRecent(self: *const Log, alloc: Allocator, label: []const u8, n_: u64) void {
        const n: usize = @intCast(@min(n_, self.samples.items.len));
        if (n == 0) return;
        const recent = alloc.alloc(Sample, n) catch return;
        defer alloc.free(recent);
        for (0..n) |i| recent[n - 1 - i] = self.get(i);
        const scratch = alloc.alloc(f64, n) catch return;
        defer alloc.free(scratch);
        log.info("{s}: {f}", .{ label, summarize(recent, scratch) });
    }
};

test "ring" {
    const testing = std.testing;
    var ring: Ring(3) = .{};
    const t: std.Io.Timestamp = .{ .nanoseconds = 0 };
    for (0..5) |i| ring.push(.{ .end = t, .update_ns = i, .draw_ns = 0, .latency_ns = null });
    try testing.expectEqual(3, ring.len);
    try testing.expectEqual(5, ring.total);
    try testing.expectEqual(4, ring.get(0).update_ns);
    try testing.expectEqual(2, ring.get(2).update_ns);
    ring.clear();
    try testing.expectEqual(0, ring.len);
}

test "log init" {
    const testing = std.testing;
    try testing.expectEqual(null, Log.init(null).interval);
    try testing.expectEqual(null, Log.init("").interval);
    try testing.expectEqual(null, Log.init("x").interval);
    try testing.expectEqual(null, Log.init("0").interval);
    try testing.expectEqual(null, Log.init("-1").interval);
    try testing.expectEqual(null, Log.init("nan").interval);
    try testing.expectEqual(0.5, Log.init("0.5").interval.?);
    try testing.expectEqual(5, Log.init("5").interval.?);
}

test "log keeps the most recent" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var l: Log = .{};
    defer l.samples.deinit(alloc);
    for (0..history + 10) |i| l.push(alloc, .{
        .end = .{ .nanoseconds = @intCast(i) },
        .update_ns = i,
        .draw_ns = 0,
        .latency_ns = null,
    });
    try testing.expectEqual(history, l.samples.items.len);
    try testing.expectEqual(history + 10, l.total);
    try testing.expectEqual(history + 9, l.get(0).update_ns);
    try testing.expectEqual(10, l.get(history - 1).update_ns);
}

test "summarize" {
    const testing = std.testing;
    var samples: [10]Sample = undefined;
    for (&samples, 0..) |*s, i| s.* = .{
        .end = .{ .nanoseconds = @intCast(i * 10 * std.time.ns_per_ms) },
        .update_ns = (i + 1) * std.time.ns_per_ms,
        .draw_ns = 0,
        .latency_ns = if (i % 2 == 0) std.time.ns_per_ms else null,
    };
    var scratch: [10]f64 = undefined;
    const sum = summarize(&samples, &scratch);
    try testing.expectEqual(10, sum.frames);
    try testing.expectApproxEqAbs(100.0, sum.fps.?, 0.001);
    try testing.expectEqual(5.0, sum.update.p50);
    try testing.expectEqual(9.0, sum.update.p90);
    try testing.expectEqual(10.0, sum.update.max);
    try testing.expectEqual(1.0, sum.latency.?.max);
}
