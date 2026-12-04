const std = @import("std");
const Allocator = std.mem.Allocator;
const cimgui = @import("dcimgui");
const widgets = @import("../widgets.zig");
const renderer = @import("../../renderer.zig");
const global = @import("../../global.zig");
const frame_stats = renderer.frame_stats;

const log = std.log.scoped(.inspector_renderer);

/// Renderer information inspector widget.
pub const Info = struct {
    features: std.AutoArrayHashMapUnmanaged(
        std.meta.Tag(renderer.Overlay.Feature),
        renderer.Overlay.Feature,
    ),

    /// The most recent changed frames, filled in by the renderer.
    /// Allocated because it's large.
    frame_stats: *FrameStats,

    const FrameStats = frame_stats.Ring(frame_stats.history);

    pub fn init(alloc: Allocator) Allocator.Error!Info {
        const ring = try alloc.create(FrameStats);
        ring.* = .{};
        return .{
            .features = .empty,
            .frame_stats = ring,
        };
    }

    pub fn deinit(self: *Info, alloc: Allocator) void {
        self.features.deinit(alloc);
        alloc.destroy(self.frame_stats);
    }

    /// Grab the features into a new allocated slice. This is used by
    pub fn overlayFeatures(
        self: *const Info,
        alloc: Allocator,
    ) Allocator.Error![]renderer.Overlay.Feature {
        // The features from our internal state.
        const features = self.features.values();

        // For now we do a dumb copy since the features have no managed
        // memory.
        const result = try alloc.dupe(
            renderer.Overlay.Feature,
            features,
        );
        errdefer alloc.free(result);

        return result;
    }

    /// Draw the renderer info window.
    pub fn draw(
        self: *Info,
        alloc: Allocator,
        open: bool,
    ) void {
        if (!open) return;

        cimgui.c.ImGui_SetNextItemOpen(true, cimgui.c.ImGuiCond_Once);
        if (cimgui.c.ImGui_CollapsingHeader("Performance", cimgui.c.ImGuiTreeNodeFlags_None)) {
            self.performance(alloc);
        }

        cimgui.c.ImGui_SetNextItemOpen(true, cimgui.c.ImGuiCond_Once);
        if (!cimgui.c.ImGui_CollapsingHeader("Overlays", cimgui.c.ImGuiTreeNodeFlags_None)) return;

        cimgui.c.ImGui_SeparatorText("Hyperlinks");
        self.overlayHyperlinks(alloc);
        cimgui.c.ImGui_SeparatorText("Semantic Prompts");
        self.overlaySemanticPrompts(alloc);
    }

    fn performance(self: *Info, alloc: Allocator) void {
        const ring = self.frame_stats;

        cimgui.c.ImGui_Text("Changed frames: %llu", @as(c_ulonglong, ring.total));
        cimgui.c.ImGui_SameLine();
        widgets.helpMarker(
            \\Only frames whose terminal content changed are counted.
            \\Update: rebuilding the frame from terminal state, including
            \\waiting for the terminal lock. Draw: CPU time drawing and
            \\presenting it (GPU work that runs asynchronously, as on
            \\Metal, isn't included). Latency: from pty output being
            \\processed to the frame showing it being drawn. While the
            \\inspector is open, pty output is parsed byte by byte,
            \\which adds to the latency.
        );
        cimgui.c.ImGui_SameLine();
        if (cimgui.c.ImGui_Button("Reset")) ring.clear();
        if (ring.len == 0) return;

        // Oldest first, as summarize expects.
        const recent = alloc.alloc(frame_stats.Sample, ring.len) catch return;
        defer alloc.free(recent);
        for (0..ring.len) |i| recent[ring.len - 1 - i] = ring.get(i);

        // Frames in the last second.
        const now: std.Io.Timestamp = .now(global.io(), .awake);
        var last_second: usize = 0;
        for (recent) |s| {
            if (frame_stats.elapsedNs(s.end, now) <= std.time.ns_per_s) last_second += 1;
        }
        cimgui.c.ImGui_Text("Last second: %d frames", @as(c_int, @intCast(last_second)));

        const scratch = alloc.alloc(f64, recent.len) catch return;
        defer alloc.free(scratch);
        const sum = frame_stats.summarize(recent, scratch);

        cimgui.c.ImGui_Text("Last %d frames (ms):", @as(c_int, @intCast(sum.frames)));
        if (cimgui.c.ImGui_BeginTable("frame_stats", 4, cimgui.c.ImGuiTableFlags_Borders |
            cimgui.c.ImGuiTableFlags_RowBg | cimgui.c.ImGuiTableFlags_SizingFixedFit))
        {
            defer cimgui.c.ImGui_EndTable();
            cimgui.c.ImGui_TableSetupColumn("", cimgui.c.ImGuiTableColumnFlags_None);
            cimgui.c.ImGui_TableSetupColumn("p50", cimgui.c.ImGuiTableColumnFlags_None);
            cimgui.c.ImGui_TableSetupColumn("p90", cimgui.c.ImGuiTableColumnFlags_None);
            cimgui.c.ImGui_TableSetupColumn("max", cimgui.c.ImGuiTableColumnFlags_None);
            cimgui.c.ImGui_TableHeadersRow();
            distRow("Update", sum.update);
            distRow("Draw", sum.draw);
            if (sum.latency) |l| distRow("Latency", l);
        }

        // Update + draw time per frame, oldest on the left.
        const totals = alloc.alloc(f32, recent.len) catch return;
        defer alloc.free(totals);
        for (recent, 0..) |s, i| {
            totals[i] = @floatCast(@as(f64, @floatFromInt(s.update_ns + s.draw_ns)) / std.time.ns_per_ms);
        }
        cimgui.c.ImGui_PlotHistogramEx(
            "##frame_times",
            totals.ptr,
            @intCast(recent.len),
            0,
            "update + draw (ms)",
            0,
            @floatCast(@max(sum.update.max + sum.draw.max, 1.0)),
            .{ .x = 0, .y = 80 },
            @sizeOf(f32),
        );
    }

    fn distRow(label: [:0]const u8, d: frame_stats.Dist) void {
        cimgui.c.ImGui_TableNextRow();
        _ = cimgui.c.ImGui_TableNextColumn();
        cimgui.c.ImGui_TextUnformatted(label.ptr);
        inline for (.{ d.p50, d.p90, d.max }) |v| {
            _ = cimgui.c.ImGui_TableNextColumn();
            cimgui.c.ImGui_Text("%.2f", v);
        }
    }

    fn overlayHyperlinks(self: *Info, alloc: Allocator) void {
        var hyperlinks: bool = self.features.contains(.highlight_hyperlinks);
        _ = cimgui.c.ImGui_Checkbox("Overlay Hyperlinks", &hyperlinks);
        cimgui.c.ImGui_SameLine();
        widgets.helpMarker("When enabled, highlights OSC8 hyperlinks.");

        if (!hyperlinks) {
            _ = self.features.swapRemove(.highlight_hyperlinks);
        } else {
            self.features.put(
                alloc,
                .highlight_hyperlinks,
                .highlight_hyperlinks,
            ) catch log.warn("error enabling hyperlink overlay feature", .{});
        }
    }

    fn overlaySemanticPrompts(self: *Info, alloc: Allocator) void {
        var semantic_prompts: bool = self.features.contains(.semantic_prompts);
        _ = cimgui.c.ImGui_Checkbox("Overlay Semantic Prompts", &semantic_prompts);
        cimgui.c.ImGui_SameLine();
        widgets.helpMarker("When enabled, highlights OSC 133 semantic prompts.");

        // Handle the checkbox results
        if (!semantic_prompts) {
            _ = self.features.swapRemove(.semantic_prompts);
        } else {
            self.features.put(
                alloc,
                .semantic_prompts,
                .semantic_prompts,
            ) catch log.warn("error enabling semantic prompt overlay feature", .{});
        }

        // Help
        cimgui.c.ImGui_Indent();
        defer cimgui.c.ImGui_Unindent();

        cimgui.c.ImGui_TextDisabled("Colors:");

        const prompt_rgb = renderer.Overlay.Color.semantic_prompt.rgb();
        const input_rgb = renderer.Overlay.Color.semantic_input.rgb();
        const prompt_col: cimgui.c.ImVec4 = .{
            .x = @as(f32, @floatFromInt(prompt_rgb.r)) / 255.0,
            .y = @as(f32, @floatFromInt(prompt_rgb.g)) / 255.0,
            .z = @as(f32, @floatFromInt(prompt_rgb.b)) / 255.0,
            .w = 1.0,
        };
        const input_col: cimgui.c.ImVec4 = .{
            .x = @as(f32, @floatFromInt(input_rgb.r)) / 255.0,
            .y = @as(f32, @floatFromInt(input_rgb.g)) / 255.0,
            .z = @as(f32, @floatFromInt(input_rgb.b)) / 255.0,
            .w = 1.0,
        };

        _ = cimgui.c.ImGui_ColorButton("##prompt_color", prompt_col, cimgui.c.ImGuiColorEditFlags_NoTooltip);
        cimgui.c.ImGui_SameLine();
        cimgui.c.ImGui_Text("Prompt");

        _ = cimgui.c.ImGui_ColorButton("##input_color", input_col, cimgui.c.ImGuiColorEditFlags_NoTooltip);
        cimgui.c.ImGui_SameLine();
        cimgui.c.ImGui_Text("Input");
    }
};
