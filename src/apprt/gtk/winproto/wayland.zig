//! Wayland protocol implementation for the Ghostty GTK apprt.
const std = @import("std");
const Allocator = std.mem.Allocator;

const gdk = @import("gdk");
const gdk_wayland = @import("gdk_wayland");
const gobject = @import("gobject");
const gtk = @import("gtk");
const layer_shell = @import("gtk4-layer-shell");

const wayland = @import("wayland");
const wl = wayland.client.wl;
const ext = wayland.client.ext;
const kde = wayland.client.kde;
const org = wayland.client.org;
const xdg = wayland.client.xdg;

const Config = @import("../../../config.zig").Config;
const Globals = @import("wayland/Globals.zig");
const Hotkeys = @import("wayland/Hotkeys.zig");
const input = @import("../../../input.zig");
const ApprtWindow = @import("../class/window.zig").Window;
const GlobalShortcuts = @import("../class/global_shortcuts.zig").GlobalShortcuts;
const BlurRegion = @import("BlurRegion.zig");
const gtk_version = @import("../gtk_version.zig");
const interpose = @import("../interpose.zig");
const step_resize = @import("../step_resize.zig");

const log = std.log.scoped(.winproto_wayland);

/// Wayland state that contains application-wide Wayland objects (e.g. wl_display).
pub const App = struct {
    display: *wl.Display,
    globals: *Globals,
    hotkeys: Hotkeys,

    pub fn init(
        alloc: Allocator,
        gdk_display: *gdk.Display,
        app_id: [:0]const u8,
        config: *const Config,
    ) !?App {
        _ = config;

        const gdk_wayland_display = gobject.ext.cast(
            gdk_wayland.WaylandDisplay,
            gdk_display,
        ) orelse return null;

        const display: *wl.Display = @ptrCast(@alignCast(
            gdk_wayland_display.getWlDisplay() orelse return error.NoWaylandDisplay,
        ));

        const globals: *Globals = try .init(alloc, display);
        errdefer globals.deinit();

        var hotkeys: Hotkeys = try .init(alloc, app_id);
        errdefer hotkeys.deinit();

        return .{
            .display = display,
            .globals = globals,
            .hotkeys = hotkeys,
        };
    }

    pub fn deinit(self: *App) void {
        self.hotkeys.deinit();
        self.globals.deinit();
    }

    pub fn bindGlobalShortcuts(
        self: *App,
        shortcuts: *GlobalShortcuts,
        config: *const Config,
    ) bool {
        const manager = self.globals.get(.vicinae_hotkey_manager) orelse return false;
        self.hotkeys.bind(manager, shortcuts, config);
        return true;
    }

    pub fn clearGlobalShortcuts(self: *App) void {
        self.hotkeys.clear();
    }

    pub fn eventMods(
        _: *App,
        _: ?*gdk.Device,
        _: gdk.ModifierType,
    ) ?input.Mods {
        return null;
    }

    pub fn supportsQuickTerminal(self: App) bool {
        _ = self;
        if (!layer_shell.isSupported()) {
            log.warn("your compositor does not support the wlr-layer-shell protocol; disabling quick terminal", .{});
            return false;
        }

        return true;
    }

    pub fn initQuickTerminal(self: *App, apprt_window: *ApprtWindow) !void {
        const window = apprt_window.as(gtk.Window);
        layer_shell.initForWindow(window);

        // Set target monitor based on config (null lets compositor decide)
        const monitor = resolveQuickTerminalMonitor(self.globals, apprt_window);
        defer if (monitor) |v| v.unref();
        layer_shell.setMonitor(window, monitor);
    }
};

/// Per-window (wl_surface) state for the Wayland protocol.
pub const Window = struct {
    apprt_window: *ApprtWindow,

    /// The Wayland surface for this window.
    surface: *wl.Surface,

    /// The context from the app where we can load our Wayland interfaces.
    globals: *Globals,

    /// Object that controls background effects like background blur.
    bg_effect: ?*ext.BackgroundEffectSurfaceV1 = null,

    /// Object that controls the decoration mode (client/server/auto)
    /// of the window.
    decoration: ?*org.KdeKwinServerDecoration = null,

    /// Object that controls the slide-in/slide-out animations of the
    /// quick terminal. Always null for windows other than the quick terminal.
    slide: ?*org.KdeKwinSlide = null,

    /// Object that, when present, denotes that the window is currently
    /// requesting attention from the user.
    activation_token: ?*xdg.ActivationTokenV1 = null,

    blur_region: BlurRegion = .empty,

    /// Whether the window was snapped to the grid since window-step-resize
    /// was last turned on.
    snapped: bool = false,

    pub fn init(
        alloc: Allocator,
        app: *App,
        apprt_window: *ApprtWindow,
    ) !Window {
        _ = alloc;

        const gtk_native = apprt_window.as(gtk.Native);
        const gdk_surface = gtk_native.getSurface() orelse return error.NotWaylandSurface;

        // This should never fail, because if we're being called at this point
        // then we've already asserted that our app state is Wayland.
        const gdk_wl_surface = gobject.ext.cast(
            gdk_wayland.WaylandSurface,
            gdk_surface,
        ) orelse return error.NoWaylandSurface;

        const wl_surface: *wl.Surface = @ptrCast(@alignCast(
            gdk_wl_surface.getWlSurface() orelse return error.NoWaylandSurface,
        ));

        // Get our decoration object so we can control the
        // CSD vs SSD status of this surface.
        const deco: ?*org.KdeKwinServerDecoration = deco: {
            const mgr = app.globals.get(.kde_decoration_manager) orelse
                break :deco null;

            const deco: *org.KdeKwinServerDecoration = mgr.create(
                wl_surface,
            ) catch |err| {
                log.warn("could not create decoration object={}", .{err});
                break :deco null;
            };

            break :deco deco;
        };

        const bg_effect: ?*ext.BackgroundEffectSurfaceV1 = bg: {
            if (gtk_version.runtimeAtLeast(4, 23, 3)) {
                // GTK 4.23.3 added an official way to do background blur,
                // so we don't need to do anything on our own.
                break :bg null;
            }

            const mgr = app.globals.get(.ext_background_effect) orelse
                break :bg null;

            const bg_effect: *ext.BackgroundEffectSurfaceV1 = mgr.getBackgroundEffect(
                wl_surface,
            ) catch |err| {
                log.warn("could not create background effect object={}", .{err});
                break :bg null;
            };

            break :bg bg_effect;
        };

        if (apprt_window.isQuickTerminal()) {
            _ = gdk.Surface.signals.enter_monitor.connect(
                gdk_surface,
                *ApprtWindow,
                enteredMonitor,
                apprt_window,
                .{},
            );
        }

        return .{
            .apprt_window = apprt_window,
            .surface = wl_surface,
            .globals = app.globals,
            .decoration = deco,
            .bg_effect = bg_effect,
        };
    }

    pub fn deinit(self: *Window) void {
        self.blur_region.deinit(self.globals.alloc);
        if (self.bg_effect) |bg| bg.destroy();
        if (self.decoration) |deco| deco.release();
        if (self.slide) |slide| slide.release();
    }

    pub fn resizeEvent(self: *Window) !void {
        self.syncBlur() catch |err| {
            log.err("failed to sync blur={}", .{err});
        };
    }

    /// Compositors know nothing of resize increments, so window-step-resize
    /// rounds interactive resizes in `snapToCells`. This only snaps the window
    /// to the grid once, as soon as its increments are known: for a new
    /// window, or with the option turned on.
    pub fn syncResizeIncrements(self: *Window) void {
        const window = self.apprt_window;
        if (!step_resize.enabled(window)) {
            self.snapped = false;
            return;
        }
        if (self.snapped) return;

        // A window that isn't floating snaps once it is.
        const gdk_surface = window.as(gtk.Native).getSurface() orelse return;
        const toplevel = gobject.ext.cast(gdk.Toplevel, gdk_surface) orelse return;
        const state = toplevel.getState();
        if (state.maximized or state.fullscreen or state.tiled) return;

        const origin = (step_resize.increments(window) orelse return).origin;
        self.snapped = true;
        window.requestSize(origin[0], origin[1]);
    }

    pub fn syncAppearance(self: *Window) !void {
        self.syncBlur() catch |err| {
            log.err("failed to sync blur={}", .{err});
        };
        self.syncDecoration() catch |err| {
            log.err("failed to sync decoration={}", .{err});
        };

        if (self.apprt_window.isQuickTerminal()) {
            self.syncQuickTerminal() catch |err| {
                log.warn("failed to sync quick terminal appearance={}", .{err});
            };
        }
    }

    pub fn clientSideDecorationEnabled(self: Window) bool {
        return switch (self.getDecorationMode()) {
            .Client => true,
            // If we support SSDs, then we should *not* enable CSDs if we prefer SSDs.
            // However, if we do not support SSDs (e.g. GNOME) then we should enable
            // CSDs even if the user prefers SSDs.
            .Server => if (self.globals.get(.kde_decoration_manager)) |_| false else true,
            .None => false,
            else => unreachable,
        };
    }

    pub fn addSubprocessEnv(self: *Window, env: *std.process.Environ.Map) !void {
        _ = self;
        _ = env;
    }

    pub fn setUrgent(self: *Window, urgent: bool) !void {
        const activation = self.globals.get(.xdg_activation) orelse return;

        // If there already is a token, destroy and unset it
        if (self.activation_token) |token| token.destroy();

        self.activation_token = if (urgent) token: {
            const token = try activation.getActivationToken();
            token.setSurface(self.surface);
            token.setListener(*Window, onActivationTokenEvent, self);
            token.commit();
            break :token token;
        } else null;
    }

    /// Update the blur state of the window.
    fn syncBlur(self: *Window) !void {
        const compositor = self.globals.get(.compositor) orelse return;
        const bg = self.bg_effect orelse return;
        if (!self.globals.state.bg_effect_capabilities.blur) return;

        const config = if (self.apprt_window.getConfig()) |v|
            v.get()
        else
            return;
        const blur = config.@"background-blur";

        if (!blur.enabled()) {
            self.blur_region.deinit(self.globals.alloc);
            bg.setBlurRegion(null);
            return;
        }

        var region: BlurRegion = try .calcForWindow(
            self.globals.alloc,
            self.apprt_window,
            self.clientSideDecorationEnabled(),
            false,
        );
        errdefer region.deinit(self.globals.alloc);

        if (region.eql(self.blur_region)) {
            // Region didn't change. Don't do anything.
            region.deinit(self.globals.alloc);
            return;
        }

        const wl_region = try compositor.createRegion();
        defer wl_region.destroy();
        for (region.slices.items) |s| wl_region.add(
            @intCast(s.x),
            @intCast(s.y),
            @intCast(s.width),
            @intCast(s.height),
        );

        bg.setBlurRegion(wl_region);
        self.blur_region.deinit(self.globals.alloc);
        self.blur_region = region;
    }

    fn syncDecoration(self: *Window) !void {
        const deco = self.decoration orelse return;

        // The protocol requests uint instead of enum so we have
        // to convert it.
        deco.requestMode(@intCast(@backingInt(self.getDecorationMode())));
    }

    fn getDecorationMode(self: Window) org.KdeKwinServerDecorationManager.Mode {
        return switch (self.apprt_window.getWindowDecoration()) {
            .auto => self.globals.state.default_deco_mode orelse .Client,
            .client => .Client,
            .server => .Server,
            .none => .None,
        };
    }

    fn syncQuickTerminal(self: *Window) !void {
        const window = self.apprt_window.as(gtk.Window);
        const config = if (self.apprt_window.getConfig()) |v|
            v.get()
        else
            return;

        layer_shell.setLayer(window, switch (config.@"gtk-quick-terminal-layer") {
            .overlay => .overlay,
            .top => .top,
            .bottom => .bottom,
            .background => .background,
        });
        layer_shell.setNamespace(window, config.@"gtk-quick-terminal-namespace");

        // Re-resolve the target monitor on every sync so that config reloads
        // and primary-output changes take effect without recreating the window.
        const target_monitor = resolveQuickTerminalMonitor(self.globals, self.apprt_window);
        defer if (target_monitor) |v| v.unref();
        layer_shell.setMonitor(window, target_monitor);

        layer_shell.setKeyboardMode(
            window,
            switch (config.@"quick-terminal-keyboard-interactivity") {
                .none => .none,
                .@"on-demand" => on_demand: {
                    if (layer_shell.getProtocolVersion() < 4) {
                        log.warn("your compositor does not support on-demand keyboard access; falling back to exclusive access", .{});
                        break :on_demand .exclusive;
                    }
                    break :on_demand .on_demand;
                },
                .exclusive => .exclusive,
            },
        );

        const anchored_edge: ?layer_shell.ShellEdge = switch (config.@"quick-terminal-position") {
            .left => .left,
            .right => .right,
            .top => .top,
            .bottom => .bottom,
            .center => null,
        };

        for (std.meta.tags(layer_shell.ShellEdge)) |edge| {
            if (anchored_edge) |anchored| {
                if (edge == anchored) {
                    layer_shell.setMargin(window, edge, 0);
                    layer_shell.setAnchor(window, edge, true);
                    continue;
                }
            }

            // Arbitrary margin - could be made customizable?
            layer_shell.setMargin(window, edge, 20);
            layer_shell.setAnchor(window, edge, false);
        }

        if (self.slide) |slide| slide.release();

        self.slide = if (anchored_edge) |anchored| slide: {
            const mgr = self.globals.get(.kde_slide_manager) orelse break :slide null;

            const slide = mgr.create(self.surface) catch |err| {
                log.warn("could not create slide object={}", .{err});
                break :slide null;
            };

            const slide_location: org.KdeKwinSlide.Location = switch (anchored) {
                .top => .top,
                .bottom => .bottom,
                .left => .left,
                .right => .right,
            };

            slide.setLocation(@intCast(@backingInt(slide_location)));
            slide.commit();
            break :slide slide;
        } else null;
    }

    /// Update the size of the quick terminal based on monitor dimensions.
    fn enteredMonitor(
        _: *gdk.Surface,
        monitor: *gdk.Monitor,
        apprt_window: *ApprtWindow,
    ) callconv(.c) void {
        const window = apprt_window.as(gtk.Window);
        const config = if (apprt_window.getConfig()) |v| v.get() else return;

        const resolved_monitor = resolveQuickTerminalMonitor(
            apprt_window.winproto().wayland.globals,
            apprt_window,
        );
        defer if (resolved_monitor) |v| v.unref();

        // Use the configured monitor for sizing if not in mouse mode.
        const size_monitor = resolved_monitor orelse monitor;

        var monitor_size: gdk.Rectangle = undefined;
        size_monitor.getGeometry(&monitor_size);

        const dims = config.@"quick-terminal-size".calculate(
            config.@"quick-terminal-position",
            .{
                .width = @intCast(monitor_size.f_width),
                .height = @intCast(monitor_size.f_height),
            },
        );

        window.setDefaultSize(@intCast(dims.width), @intCast(dims.height));
    }

    fn onActivationTokenEvent(
        token: *xdg.ActivationTokenV1,
        event: xdg.ActivationTokenV1.Event,
        self: *Window,
    ) void {
        const activation = self.globals.get(.xdg_activation) orelse return;
        const current_token = self.activation_token orelse return;

        if (token.getId() != current_token.getId()) {
            log.warn("received event for unknown activation token; ignoring", .{});
            return;
        }

        switch (event) {
            .done => |done| {
                activation.activate(done.token, self.surface);
                token.destroy();
                self.activation_token = null;
            },
        }
    }
};

/// Resolve the quick-terminal-screen config to a specific monitor.
/// Returns null to let the compositor decide (used for .mouse mode).
/// Caller owns the returned ref and must unref it.
fn resolveQuickTerminalMonitor(
    globals: *Globals,
    apprt_window: *ApprtWindow,
) ?*gdk.Monitor {
    const config = if (apprt_window.getConfig()) |v| v.get() else return null;

    switch (config.@"quick-terminal-screen") {
        .mouse => return null,
        .main, .@"macos-menu-bar" => {},
    }

    const display = apprt_window.as(gtk.Widget).getDisplay();
    const monitors = display.getMonitors();

    // Try to find the monitor matching the primary output name.
    if (globals.state.primary_output_name) |stored_name| {
        var i: u32 = 0;
        while (monitors.getObject(i)) |item| : (i += 1) {
            const monitor = gobject.ext.cast(gdk.Monitor, item) orelse {
                item.unref();
                continue;
            };
            if (monitor.getConnector()) |connector_z| {
                if (std.mem.orderZ(u8, connector_z, stored_name) == .eq) {
                    return monitor;
                }
            }
            monitor.unref();
        }
    }

    // Fall back to the first monitor in the list.
    const first = monitors.getObject(0) orelse return null;
    return gobject.ext.cast(gdk.Monitor, first) orelse {
        first.unref();
        return null;
    };
}

/// For window-step-resize, we round xdg_toplevel configure sizes down to
/// whole cells before GTK sees them, as xdg-shell allows for floating
/// windows. This wraps the configure handler of the listener GTK adds. Only
/// GTK creates xdg_toplevels in our process, so its listener data is always
/// the toplevel's GdkSurface.
export fn wl_proxy_add_listener(
    proxy: *wl.Proxy,
    implementation: [*]const ?*const anyopaque,
    data: ?*anyopaque,
) callconv(.c) c_int {
    const real = interpose.next(*const fn (
        *wl.Proxy,
        [*]const ?*const anyopaque,
        ?*anyopaque,
    ) callconv(.c) c_int, "wl_proxy_add_listener");

    if (!std.mem.eql(u8, std.mem.span(wl_proxy_get_class(proxy)), "xdg_toplevel"))
        return real(proxy, implementation, data);

    // Event count by version: configure and close, then configure_bounds
    // (v4) and wm_capabilities (v5). Leave unknown versions alone.
    const events: usize = switch (proxy.getVersion()) {
        1...3 => 2,
        4 => 3,
        5...7 => 4,
        else => return real(proxy, implementation, data),
    };
    @memcpy(toplevel_listener[0..events], implementation[0..events]);
    gtk_configure = @ptrCast(@alignCast(implementation[0]));
    toplevel_listener[0] = @ptrCast(&configureToplevel);
    return real(proxy, &toplevel_listener, data);
}

const ConfigureFn = *const fn (
    ?*anyopaque,
    *anyopaque,
    i32,
    i32,
    *const wl.Array,
) callconv(.c) void;

extern fn wl_proxy_get_class(proxy: *wl.Proxy) [*:0]const u8;

var gtk_configure: ?ConfigureFn = null;
var toplevel_listener: [4]?*const anyopaque = @splat(null);

// xdg_toplevel states; xdg-shell isn't among our generated protocols. Later
// versions add suspended and constrained_*, which leave a window floating.
const state_maximized: u32 = 1;
const state_fullscreen: u32 = 2;
const state_resizing: u32 = 3;
const state_tiled_left: u32 = 5;
const state_tiled_bottom: u32 = 8;

/// The window in an interactive resize, and its resize increments at the
/// start of it. Only one window is resized interactively at a time.
var resize: ?struct {
    surface: *gdk.Surface,
    increments: step_resize.Increments,
} = null;

fn configureToplevel(
    data: ?*anyopaque,
    toplevel: *anyopaque,
    width: i32,
    height: i32,
    states: *const wl.Array,
) callconv(.c) void {
    var w = width;
    var h = height;
    snapToCells(data, states.slice(u32), &w, &h);
    gtk_configure.?(data, toplevel, w, h, states);
}

fn snapToCells(data: ?*anyopaque, states: []const u32, width: *i32, height: *i32) void {
    const gdk_surface: *gdk.Surface = @ptrCast(@alignCast(data orelse return));

    // Only interactive resizes, and the configure ending one, of floating
    // windows.
    var resizing = false;
    var floating = true;
    for (states) |state| switch (state) {
        state_maximized, state_fullscreen, state_tiled_left...state_tiled_bottom => floating = false,
        state_resizing => resizing = true,
        else => {},
    };
    const ongoing: ?step_resize.Increments = if (resize) |r|
        if (r.surface == gdk_surface) r.increments else null
    else
        null;
    if (ongoing != null and !resizing) resize = null;
    if (!floating or width.* <= 0 or height.* <= 0) return;
    if (!resizing and ongoing == null) return;

    const window = gobject.ext.cast(
        ApprtWindow,
        gtk.Native.getForSurface(gdk_surface) orelse return,
    ) orelse return;
    const inc = ongoing orelse step_resize.increments(window) orelse return;
    if (resizing) resize = .{ .surface = gdk_surface, .increments = inc };

    // GTK keeps the window at least at its minimum size, and the minimum
    // height can depend on the width (e.g. a wrapping header bar).
    const widget = window.as(gtk.Widget);
    const scale = gdk_surface.getScale();
    var min_width: c_int = 0;
    var min_height: c_int = 0;
    widget.measure(.horizontal, -1, &min_width, null, null, null);
    width.* = snapAxis(width.*, inc.origin[0], min_width, inc.cell[0], scale);
    widget.measure(.vertical, width.*, &min_height, null, null, null);
    height.* = snapAxis(height.*, inc.origin[1], min_height, inc.cell[1], scale);
}

/// Steps from `origin` in whole cells (device pixels / scale), like macOS's
/// contentResizeIncrements, never exceeding `proposed` (logical pixels). GTK
/// won't shrink the window below `min`, which would leave it off the grid, so
/// stop at the smallest step at or above `min` instead.
fn snapAxis(proposed: i32, origin: i32, min: i32, cell: u32, scale: f64) i32 {
    const cell_logical = @as(f64, @floatFromInt(cell)) / scale;
    if (cell == 0 or origin <= 0 or @as(f64, @floatFromInt(proposed)) < cell_logical) return proposed;

    // Step in the fewest cells that make a whole logical length, e.g. two of
    // an odd cell size at scale 2, so that every step stays on the grid.
    var cells: f64 = 1;
    while (cells <= 8) : (cells += 1) {
        const len = cells * cell_logical;
        if (@abs(len - @round(len)) < 1e-6) break;
    } else cells = 1;
    const inc = cells * cell_logical;
    const down = @floor(@as(f64, @floatFromInt(proposed - origin)) / inc);
    const up = @ceil(@as(f64, @floatFromInt(min - origin)) / inc - 1e-6);
    const step = origin + @as(i32, @intFromFloat(@ceil(@max(down, up) * inc - 1e-6)));
    return if (down >= up) @min(proposed, step) else step;
}
