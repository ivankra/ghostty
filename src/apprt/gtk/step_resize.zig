const gtk = @import("gtk");

const ext = @import("ext.zig");
const SplitTree = @import("class/split_tree.zig").SplitTree;
const Surface = @import("class/surface.zig").Surface;
const Window = @import("class/window.zig").Window;

pub const Increments = struct {
    /// The step: the active surface's cell size, in device pixels.
    cell: [2]u32,

    /// The window size the steps start from, in logical pixels, near the
    /// current size and on the grid.
    origin: [2]i32,

    /// The window size with none of the active surface's cells, in device
    /// pixels: `origin` is this plus whole cells. Like the other sizes here,
    /// this is the window's own size, without any client-side shadows.
    base: [2]i32,

    /// The same increments, but stepping through `size` (device pixels).
    pub fn through(self: Increments, size: [2]i32) Increments {
        var result = self;
        for (0..2) |i| {
            const cell: i32 = @intCast(self.cell[i]);
            result.base[i] = self.base[i] + @mod(size[i] - self.base[i], cell);
        }
        return result;
    }
};

/// Whether window-step-resize applies to the window.
pub fn enabled(window: *Window) bool {
    const config = (window.getConfig() orelse return false).get();
    return config.@"window-step-resize" and !window.isQuickTerminal();
}

/// The window's resize increments, or null if window-step-resize is off or
/// they aren't known yet, e.g. before the active surface has a size.
pub fn increments(window: *Window) ?Increments {
    if (!enabled(window)) return null;

    const surface = window.getActiveSurface() orelse return null;
    const size = (surface.core() orelse return null).size;
    if (size.cell.width == 0 or size.cell.height == 0) return null;

    const widget = window.as(gtk.Widget);
    const scale = (window.as(gtk.Native).getSurface() orelse return null).getScale();
    const current = [2]i32{ widget.getWidth(), widget.getHeight() };
    const origin = gridSize(surface, current);
    const cell = [2]u32{ size.cell.width, size.cell.height };
    const terminal = size.terminal();
    const cells = [2]u32{ terminal.width, terminal.height };

    // Everything but the active surface's cells, then as many cells as fit
    // in the rest of `origin`.
    var base: [2]i32 = undefined;
    for (0..2) |i| {
        const other = @round(@as(f64, @floatFromInt(current[i])) * scale) -
            @as(f64, @floatFromInt(cells[i]));
        const rest = @round(@as(f64, @floatFromInt(origin[i])) * scale) - other;
        if (other < 0 or rest < 0) return null; // Mid-layout.
        base[i] = @intFromFloat(other + @mod(rest, @as(f64, @floatFromInt(cell[i]))));
    }

    return .{ .cell = cell, .origin = origin, .base = base };
}

/// The window size (logical pixels) nearest `size` at which the surface in
/// the bottom-right corner of `surface`'s split tree, which gets the rest of
/// the window, fills whole cells. With splits, keep a pixel, which a split
/// rounded to a fractional cell size can take.
fn gridSize(surface: *Surface, size: [2]i32) [2]i32 {
    const split_corner = cornerSurface(surface);
    const corner = split_corner orelse surface;
    const slack: i32 = @intFromBool(split_corner != null);
    return .{
        corner.snapToGrid(.horizontal, size[0], size[0]) + slack,
        corner.snapToGrid(.vertical, size[1], size[1]) + slack,
    };
}

/// The surface in the bottom-right corner of the split tree of `surface`, if
/// it has splits.
fn cornerSurface(surface: *Surface) ?*Surface {
    const split_tree = ext.getAncestor(SplitTree, surface.as(gtk.Widget)) orelse return null;
    const tree = split_tree.getTree() orelse return null;
    if (tree.zoomed != null or tree.nodes.len <= 1) return null;
    return switch (tree.nodes[tree.deepest(.right, .root).idx()]) {
        .leaf => |v| v,
        .split => unreachable,
    };
}
