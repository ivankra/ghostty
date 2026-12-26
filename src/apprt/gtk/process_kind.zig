//! Classify a terminal's foreground process the way Ptyxis does, so the
//! titlebar can be tinted while running as root or in a remote session.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

pub const Kind = enum { none, superuser, remote };

/// Executable names treated as remote sessions (from Ptyxis' agent).
const remote_exes = [_][]const u8{
    "mosh", "mosh-client", "rlogin", "scp", "sftp", "slogin", "ssh", "telnet",
};

pub fn get(pid: u64) Kind {
    // Only Linux has the /proc layout we rely on.
    if (comptime builtin.os.tag != .linux) return .none;

    var path_buf: [32]u8 = undefined;
    const proc = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}", .{pid}, 0) catch return .none;

    // /proc/<pid> is owned by the process' effective uid.
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, proc, 0, .{ .UID = true }, &st)) != .SUCCESS) return .none;
    if (st.uid == 0) return .superuser;

    const exe_path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/exe", .{pid}, 0) catch return .none;
    var exe_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = linux.readlink(exe_path, &exe_buf, exe_buf.len);
    if (linux.errno(len) != .SUCCESS) return .none;
    const exe = std.fs.path.basename(exe_buf[0..len]);
    for (remote_exes) |name| {
        if (std.mem.eql(u8, exe, name)) return .remote;
    }
    return .none;
}
