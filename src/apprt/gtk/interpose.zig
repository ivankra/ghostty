//! Wrapping C library functions that GTK calls, where GTK has no API for
//! what we need: an exported function of the same name in the executable
//! wins over the library's, and calls the library's via dlsym(RTLD_NEXT).
//! This relies on the library being linked dynamically.
const std = @import("std");
const builtin = @import("builtin");

comptime {
    if (builtin.output_mode != .Exe or builtin.link_mode != .dynamic)
        @compileError("wrapping library functions needs a dynamically linked executable");
}

/// From dlfcn.h: (void *)-1 on glibc and FreeBSD. Missing in std.c.
const RTLD_NEXT: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize));

/// The library function `name` that the exported function of that name wraps.
pub fn next(comptime F: type, comptime name: [:0]const u8) F {
    const cache = struct {
        var f: ?F = null;
    };
    return cache.f orelse {
        const sym = std.c.dlsym(RTLD_NEXT, name) orelse @panic(name ++ " not found");
        const f: F = @ptrCast(@alignCast(sym));
        cache.f = f;
        return f;
    };
}
