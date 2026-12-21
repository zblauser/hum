const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");

pub const Handle = opaque {};

pub const FORMAT_STRING: c_int = 1;
pub const FORMAT_FLAG: c_int = 3;
pub const FORMAT_DOUBLE: c_int = 5;
pub const FORMAT_NODE: c_int = 6;
pub const FORMAT_NODE_MAP: c_int = 8;

pub const EVENT_NONE: c_int = 0;
pub const EVENT_SHUTDOWN: c_int = 1;
pub const EVENT_END_FILE: c_int = 7;
pub const EVENT_FILE_LOADED: c_int = 8;
pub const EVENT_IDLE: c_int = 11;
pub const EVENT_AUDIO_RECONFIG: c_int = 18;

pub const END_FILE_REASON_EOF: c_int = 0;
pub const END_FILE_REASON_ERROR: c_int = 4;

pub const Event = extern struct {
    event_id: c_int,
    @"error": c_int,
    reply_userdata: u64,
    data: ?*anyopaque,
};

pub const EndFile = extern struct {
    reason: c_int,
    @"error": c_int,
};

pub const Node = extern struct {
    u: extern union {
        string: [*:0]const u8,
        flag: c_int,
        int64: i64,
        double: f64,
        list: *NodeList,
        ba: *anyopaque,
    },
    format: c_int,
};

pub const NodeList = extern struct {
    num: c_int,
    values: ?[*]Node,
    keys: ?[*][*:0]const u8,
};

pub const Argv = [*:null]const ?[*:0]const u8;

pub const Api = struct {
    create: *const fn () callconv(.c) ?*Handle,
    set_option_string: *const fn (*Handle, [*:0]const u8, [*:0]const u8) callconv(.c) c_int,
    set_property_string: *const fn (*Handle, [*:0]const u8, [*:0]const u8) callconv(.c) c_int,
    initialize: *const fn (*Handle) callconv(.c) c_int,
    terminate_destroy: *const fn (*Handle) callconv(.c) void,
    command: *const fn (*Handle, Argv) callconv(.c) c_int,
    get_property: *const fn (*Handle, [*:0]const u8, c_int, *anyopaque) callconv(.c) c_int,
    set_property: *const fn (*Handle, [*:0]const u8, c_int, *anyopaque) callconv(.c) c_int,
    free: *const fn (?*anyopaque) callconv(.c) void,
    free_node_contents: *const fn (*Node) callconv(.c) void,
    wait_event: *const fn (*Handle, f64) callconv(.c) *Event,
    error_string: *const fn (c_int) callconv(.c) [*:0]const u8,
    client_api_version: *const fn () callconv(.c) c_ulong,
};

pub const Error = error{MpvMissing};

const system_paths = switch (builtin.os.tag) {
    .macos => [_][:0]const u8{
        "/opt/homebrew/lib/libmpv.2.dylib",
        "/usr/local/lib/libmpv.2.dylib",
        "/opt/local/lib/libmpv.2.dylib",
    },
    .windows => [_][:0]const u8{ "libmpv-2.dll", "mpv-2.dll", "mpv-1.dll" },
    else => [_][:0]const u8{ "libmpv.so.2", "libmpv.so.1", "/home/linuxbrew/.linuxbrew/lib/libmpv.so.2" },
};

const lib_name = switch (builtin.os.tag) {
    .macos => "lib/libmpv.2.dylib",
    .windows => "bin/libmpv-2.dll",
    else => "lib/libmpv.so.2",
};

const prefix_path: [:0]const u8 = if (build_options.mpv_prefix.len > 0)
    build_options.mpv_prefix ++ "/" ++ lib_name
else
    "";

var api: Api = undefined;
var loaded: ?[:0]const u8 = null;
var why_buf: [256]u8 = undefined;
var why: []const u8 = "";

pub fn load() Error!*const Api {
    if (loaded != null) return &api;
    const prefixed = [_][:0]const u8{prefix_path};
    for (prefixed ++ system_paths) |path| {
        if (path.len == 0) continue;
        if (tryOpen(path)) |a| {
            api = a;
            loaded = path;
            return &api;
        }
    }
    return error.MpvMissing;
}

pub fn failure() []const u8 {
    return why;
}

pub fn describe(buf: []u8) ?[]const u8 {
    const path = loaded orelse return null;
    const v = api.client_api_version();
    return std.fmt.bufPrint(buf, "{s} (api {d}.{d})", .{ path, v >> 16, v & 0xffff }) catch null;
}

const dl = if (builtin.os.tag == .windows) struct {
    const Lib = *opaque {};
    const MOD_NOT_FOUND = 126;
    extern "kernel32" fn LoadLibraryA([*:0]const u8) callconv(.winapi) ?Lib;
    extern "kernel32" fn GetProcAddress(Lib, [*:0]const u8) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn FreeLibrary(Lib) callconv(.winapi) c_int;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;

    fn open(path: [:0]const u8) ?Lib {
        return LoadLibraryA(path) orelse {
            const e = GetLastError();
            if (e != MOD_NOT_FOUND) note("{s}: windows error {d}", .{ path, e });
            return null;
        };
    }
    fn sym(lib: Lib, name: [:0]const u8) ?*anyopaque {
        return GetProcAddress(lib, name);
    }
    fn close(lib: Lib) void {
        _ = FreeLibrary(lib);
    }
} else struct {
    const Lib = *anyopaque;

    fn open(path: [:0]const u8) ?Lib {
        return std.c.dlopen(path, .{ .LAZY = true, .GLOBAL = true }) orelse {
            const msg = std.mem.span(std.c.dlerror() orelse return null);
            if (std.ascii.findIgnoreCase(msg, "no such file") == null) note("{s}", .{msg});
            return null;
        };
    }
    fn sym(lib: Lib, name: [:0]const u8) ?*anyopaque {
        return std.c.dlsym(lib, name);
    }
    fn close(lib: Lib) void {
        _ = std.c.dlclose(lib);
    }
};

fn tryOpen(path: [:0]const u8) ?Api {
    const lib = dl.open(path) orelse return null;
    var out: Api = undefined;
    const info = @typeInfo(Api).@"struct";
    inline for (info.field_names) |name| {
        const sym = dl.sym(lib, "mpv_" ++ name) orelse {
            note("{s}: no mpv_{s}", .{ path, name });
            dl.close(lib);
            return null;
        };
        @field(out, name) = @ptrCast(@alignCast(sym));
    }
    const major = out.client_api_version() >> 16;
    if (major < 1 or major > 2) {
        note("{s}: client api {d} unsupported", .{ path, major });
        dl.close(lib);
        return null;
    }
    return out;
}

pub fn mprisPlugin(buf: []u8) ?[:0]const u8 {
    if (builtin.os.tag == .macos or builtin.os.tag == .windows) return null;
    const system = [_][:0]const u8{
        "/etc/mpv/scripts/mpris.so",
        "/usr/lib/mpv-mpris/mpris.so",
        "/usr/local/etc/mpv/scripts/mpris.so",
    };
    for (system) |path| {
        if (std.c.access(path, 0) == 0) return path;
    }
    const user = if (std.c.getenv("XDG_CONFIG_HOME")) |x|
        std.fmt.bufPrintSentinel(buf, "{s}/mpv/scripts/mpris.so", .{std.mem.span(x)}, 0)
    else if (std.c.getenv("HOME")) |h|
        std.fmt.bufPrintSentinel(buf, "{s}/.config/mpv/scripts/mpris.so", .{std.mem.span(h)}, 0)
    else
        return null;
    const path = user catch return null;
    return if (std.c.access(path, 0) == 0) path else null;
}

fn note(comptime fmt: []const u8, args: anytype) void {
    why = std.fmt.bufPrint(&why_buf, fmt, args) catch why_buf[0..];
}
