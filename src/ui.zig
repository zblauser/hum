const std = @import("std");

const fsutil = @import("fsutil.zig");
const term = @import("term.zig");

const api = @import("api.zig");
const stream = @import("stream.zig");
const art_mod = @import("art.zig");
const player = @import("player.zig");
const suggest = @import("suggest.zig");
const history = @import("history.zig");
const playlist = @import("playlist.zig");
const track_mod = @import("track.zig");
const library = @import("library.zig");
const feed = @import("feed.zig");
const theme_mod = @import("theme.zig");
const text_mod = @import("text.zig");
const config = @import("config.zig");
const log = @import("log.zig");
const vis = @import("vis.zig");
const VERSION = @import("build_options").version;

const RESTORE_SEQ = MOUSE_OFF ++ PASTE_OFF ++ "\x1b[?25h\x1b[?1049l";
const SUGGEST_DEBOUNCE_MS: i32 = 250;
const MAX_SUGGESTIONS: usize = 24;
const MAX_LOCAL_HITS: usize = 12;
const MAX_LIB_NAMES: usize = 8;
const MAX_RESULTS: usize = 50;
const MAX_NAV: usize = 16;

const NavFrame = struct {
    tracks: []api.Track,
    sel: usize,
    scroll: usize,
    crumb: []const u8,
    more: api.More,
};
const TICK_MS_PLAYING: i32 = 100;
const TICK_MS_IDLE: i32 = 250;
const TICK_MS_VIS: i32 = vis.TICK_MS;
const VIS_LABEL_TICKS: u64 = 2000 / vis.TICK_MS;
const MAX_FLIPBOOKS = 32;
const QUEUE_PANEL_COLS = 30;
const STRIP_COLS = 48;
const MOUSE_ON = "\x1b[?1000h\x1b[?1006h";
const MOUSE_OFF = "\x1b[?1006l\x1b[?1000l";
const WHEEL_ROWS = 2;
const SEEK_SHORT_S: f64 = 10;
const SEEK_LONG_S: f64 = 60;
const VOLUME_STEP: f64 = 5;
const PASTE_ON = "\x1b[?2004h";
const PASTE_OFF = "\x1b[?2004l";
const MAX_PASTE = 4096;
const MAX_MODE_HITS = 12;
var shuffle_salt: u64 = 0;
const SPLASH_MS: i32 = 1600;

const Phase = enum { typing, results, picker, queue };
const Repeat = enum { off, track, queue };

const Scope = enum {
    both,
    youtube,
    library,

    fn label(self: Scope) []const u8 {
        return switch (self) {
            .both => "both",
            .youtube => "youtube",
            .library => "library",
        };
    }

    fn byName(name: []const u8) Scope {
        if (std.mem.eql(u8, name, "youtube")) return .youtube;
        if (std.mem.eql(u8, name, "library")) return .library;
        return .both;
    }

    fn next(self: Scope) Scope {
        return switch (self) {
            .both => .youtube,
            .youtube => .library,
            .library => .both,
        };
    }

    fn wantsYoutube(self: Scope) bool {
        return self != .library;
    }

    fn wantsLibrary(self: Scope) bool {
        return self != .youtube;
    }
};

const State = struct {
    phase: Phase = .typing,
    query: std.ArrayList(u8) = .empty,
    suggestions: [][]const u8 = &.{},
    sel_row: ?usize = null,
    scroll_row: usize = 0,
    last_fetched_buf: [512]u8 = undefined,
    last_fetched_len: usize = 0,
    filter: api.Filter = .all,
    scope: Scope = .both,

    tracks: []api.Track = &.{},
    sel_track: usize = 0,
    scroll_track: usize = 0,

    lib_entries: []library.Entry = &.{},
    lib_ready: bool = false,
    lib_cache_path: []const u8 = "",
    music_dir: []const u8 = "",
    lib_artist: []const u8 = "",
    lib_album: []const u8 = "",
    in_library: bool = false,
    in_feeds: bool = false,
    feeds_path: []const u8 = "",
    feed_title: []const u8 = "",
    scanning: bool = false,
    scan_count: usize = 0,
    local_hits: []api.Track = &.{},
    env: ?*std.process.Environ.Map = null,

    playlists: []playlist.Entry = &.{},
    pl_path: []const u8 = "",
    view_pl: ?usize = null,
    picker_sel: usize = 0,
    picker_scroll: usize = 0,
    picker_name: std.ArrayList(u8) = .empty,
    picker_track: ?api.Track = null,
    picker_from: Phase = .typing,

    status: []const u8 = "",
    status_buf: [192]u8 = undefined,
    pl_del_pending: bool = false,
    hist: []const []const u8 = &.{},
    hist_path: []const u8 = "",
    config_path: []const u8 = "",
    theme: theme_mod.Theme = theme_mod.default,
    theme_idx: usize = 0,

    pl: ?*player.Player = null,
    pl_opts: player.Player.Options = .{},
    next: ?*stream.Prefetch = null,
    next_queued: bool = false,
    autoplay: bool = true,
    art_job: ?*art_mod.Job = null,
    lyrics_view: bool = false,
    lyrics_job: ?*api.LyricsJob = null,
    lyrics_scroll: usize = 0,
    lyrics_manual: bool = false,
    radio_seed: [16]u8 = undefined,
    radio_seed_len: usize = 0,
    queue: []api.Track = &.{},
    queue_idx: usize = 0,
    queue_sel: usize = 0,
    queue_scroll: usize = 0,
    queue_from: Phase = .typing,
    now_track: ?api.Track = null,
    connecting: bool = false,
    ytdlp_age: ?u32 = null,
    ytdlp_checked: bool = false,
    volume: f64 = 100,
    repeat: Repeat = .off,

    tick: u64 = 0,
    mouse: bool = true,
    body_top: usize = 0,
    body_rows: usize = 0,
    np_top: usize = 0,
    np_bar_cols: usize = 0,
    np_label_cols: usize = 0,
    np_compact: bool = false,
    np_vol_x: usize = 0,
    np_arc_row: ?usize = null,
    np_next_row: ?usize = null,
    hint: []const u8 = "",
    hint_row: usize = 0,
    mode_row: ?usize = null,
    mode_hits: [MAX_MODE_HITS]ModeHit = undefined,
    mode_hit_len: usize = 0,
    vis_rect: Rect = .{},
    panel_rect: Rect = .{},
    panel_top: ?usize = null,
    drag_from: ?usize = null,
    vis_view: bool = false,
    vis_idx: usize = 0,
    vis_label_at: ?u64 = null,
    vis_motion: vis.Motion = .{},
    vis_bufs: vis.Buffers = .{},
    vis_meter: vis.Meter = .{},
    vis_audio_tick: u64 = 0,
    flipbooks: []const vis.Flipbook = &.{},
    vis_arena: std.heap.ArenaAllocator = undefined,

    search_arena: std.heap.ArenaAllocator = undefined,
    nav: [MAX_NAV]NavFrame = undefined,
    nav_len: usize = 0,
    yt_crumb: []const u8 = "",
    more: api.More = .none,

    sug_arena: std.heap.ArenaAllocator = undefined,

    play_arena: std.heap.ArenaAllocator = undefined,

    hist_arena: std.heap.ArenaAllocator = undefined,

    lib_arena: std.heap.ArenaAllocator = undefined,

    idx_arena: std.heap.ArenaAllocator = undefined,

    hit_arena: std.heap.ArenaAllocator = undefined,

    draw_buf: std.ArrayList(u8) = .empty,
};

pub fn run(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    env: *std.process.Environ.Map,
    theme: theme_mod.Theme,
    theme_idx: usize,
) !void {
    const orig_termios = try term.enterRaw();
    defer term.restore(orig_termios);
    term.exitOnInterrupt(RESTORE_SEQ);

    try term.writeAll("\x1b[?1049h\x1b[?25l");
    defer term.writeAll("\x1b[?25h\x1b[?1049l") catch {};

    {
        const sz = term.size();
        log.write("start: term {d}x{d} rows/cols", .{ sz.rows, sz.cols });
    }
    var state: State = .{ .theme = theme, .theme_idx = theme_idx };
    const splash_off = blk: {
        const p = config.path(arena, env) catch break :blk false;
        const v = config.loadKey(arena, p, .splash) orelse break :blk false;
        break :blk std.mem.eql(u8, v, "off");
    };
    if (!splash_off) showSplash(theme) catch {};
    state.search_arena = std.heap.ArenaAllocator.init(gpa);
    state.sug_arena = std.heap.ArenaAllocator.init(gpa);
    state.play_arena = std.heap.ArenaAllocator.init(gpa);
    state.hist_arena = std.heap.ArenaAllocator.init(gpa);
    state.lib_arena = std.heap.ArenaAllocator.init(gpa);
    state.idx_arena = std.heap.ArenaAllocator.init(gpa);
    state.hit_arena = std.heap.ArenaAllocator.init(gpa);
    state.env = env;
    state.lib_cache_path = library.cachePath(arena, env) catch "";
    state.feeds_path = feed.path(arena, env) catch "";
    state.hist_path = history.path(arena, env) catch "";
    state.pl_path = playlist.path(arena, env) catch "";
    reloadPlaylists(&state);
    state.config_path = config.path(arena, env) catch "";
    if (state.config_path.len > 0) {
        if (config.loadKey(arena, state.config_path, .volume)) |v| {
            state.volume = std.math.clamp(std.fmt.parseFloat(f64, v) catch 100, 0, 100);
        }
        state.music_dir = config.loadKey(arena, state.config_path, .music_dir) orelse "";
        if (config.loadKey(arena, state.config_path, .scope)) |sc| state.scope = Scope.byName(sc);
        if (config.loadKey(arena, state.config_path, .filter)) |f| state.filter = std.meta.stringToEnum(api.Filter, f) orelse .all;
        if (state.scope == .library and state.filter == .videos) state.filter = .all;
    }
    if (state.config_path.len > 0) {
        if (config.loadKey(arena, state.config_path, .mouse)) |m| state.mouse = !std.mem.eql(u8, m, "off");
        if (config.loadKey(arena, state.config_path, .gapless)) |g| state.pl_opts.gapless = !std.mem.eql(u8, g, "off");
        if (config.loadKey(arena, state.config_path, .replaygain)) |r| state.pl_opts.replaygain = replaygainMode(r);
        if (config.loadKey(arena, state.config_path, .spectrum)) |sp| state.pl_opts.spectrum = !std.mem.eql(u8, sp, "off");
        if (config.loadKey(arena, state.config_path, .autoplay)) |ap| state.autoplay = !std.mem.eql(u8, ap, "off");
    }
    if (state.mouse) term.writeAll(MOUSE_ON) catch {};
    defer if (state.mouse) term.writeAll(MOUSE_OFF) catch {};
    term.writeAll(PASTE_ON) catch {};
    defer term.writeAll(PASTE_OFF) catch {};
    state.vis_arena = std.heap.ArenaAllocator.init(gpa);
    state.flipbooks = loadFlipbooks(state.vis_arena.allocator(), io, state.config_path);
    if (state.config_path.len > 0) {
        if (config.loadKey(arena, state.config_path, .visualizer)) |v| state.vis_idx = vis.indexOf(v, state.flipbooks) orelse 0;
    }
    if (state.hist_path.len > 0) {
        state.hist = history.load(state.hist_arena.allocator(), state.hist_path) catch &.{};
    }
    state.suggestions = try history.match(state.sug_arena.allocator(), state.hist, "", MAX_SUGGESTIONS);

    defer {
        state.query.deinit(gpa);
        state.picker_name.deinit(gpa);
        state.draw_buf.deinit(gpa);
        state.lib_arena.deinit();
        state.idx_arena.deinit();
        state.hit_arena.deinit();
        state.search_arena.deinit();
        state.sug_arena.deinit();
        state.play_arena.deinit();
        state.hist_arena.deinit();
        state.vis_bufs.deinit(gpa);
        state.vis_arena.deinit();
        dropNext(&state);
        if (state.art_job) |j| j.release();
        if (state.lyrics_job) |j| j.release();
        if (state.pl) |p| {
            p.deinit();
            gpa.destroy(p);
        }
    }

    while (true) {
        draw(gpa, &state) catch |err| survive(&state, "draw", err);

        const playing = state.pl != null and (state.pl.?.has_track);
        const timeout: i32 = if (playing and state.vis_view) TICK_MS_VIS else if (playing) TICK_MS_PLAYING else TICK_MS_IDLE;

        if (state.pl) |p| {
            while (true) {
                const ev = p.pollEvent();
                if (ev == .none) break;
                handlePlayerEvent(gpa, arena, io, &state, ev) catch |err| survive(&state, "player event", err);
            }
            autoRadio(gpa, io, &state);
            syncArt(gpa, io, &state);
            syncLyrics(gpa, io, &state);
            syncNext(gpa, io, &state);
        }

        if (injected != null or try term.waitInput(timeout)) {
            const cont = handleKey(gpa, arena, io, &state) catch |err| blk: {
                survive(&state, "key", err);
                break :blk true;
            };
            if (!cont) return;
        } else {
            state.tick +%= 1;
            if (state.phase == .typing and !std.mem.eql(u8, state.query.items, lastFetched(&state))) {
                refreshSuggestions(gpa, io, &state) catch |err| survive(&state, "suggest", err);
            }
        }
    }
}

fn showSplash(th: theme_mod.Theme) !void {
    const art = [_][]const u8{
        "██╗  ██╗██╗   ██╗███╗   ███╗",
        "██║  ██║██║   ██║████╗ ████║",
        "███████║██║   ██║██╔████╔██║",
        "██╔══██║██║   ██║██║╚██╔╝██║",
        "██║  ██║╚██████╔╝██║ ╚═╝ ██║",
        "╚═╝  ╚═╝ ╚═════╝ ╚═╝     ╚═╝",
    };
    const art_cols: usize = 28;
    const sz = term.size();

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.heap.page_allocator);
    const a = std.heap.page_allocator;

    try buf.appendSlice(a, "\x1b[2J\x1b[H");

    if (sz.cols < art_cols + 4 or sz.rows < 12) {
        try buf.print(a, "\r\n  {s}♫ hum{s} — terminal media player\r\n", .{ th.accent_strong, th.reset });
        try buf.print(a, "  {s}v{s}{s}\r\n", .{ th.dim, VERSION, th.reset });
    } else {
        const pad = (sz.cols -| art_cols) / 2;
        var blank: usize = (sz.rows -| (art.len + 4)) / 2;
        while (blank > 0) : (blank -= 1) try buf.appendSlice(a, "\r\n");

        for (art) |line| {
            var i: usize = 0;
            while (i < pad) : (i += 1) try buf.append(a, ' ');
            try buf.print(a, "{s}{s}{s}\r\n", .{ th.accent_strong, line, th.reset });
        }
        const tag = "terminal media player";
        const tag_pad = (sz.cols -| visibleCols(tag)) / 2;
        var j: usize = 0;
        while (j < tag_pad) : (j += 1) try buf.append(a, ' ');
        try buf.print(a, "{s}{s}{s}\r\n\r\n", .{ th.dim, tag, th.reset });

        var vbuf: [32]u8 = undefined;
        const ver = std.fmt.bufPrint(&vbuf, "v{s} · press any key", .{VERSION}) catch "";
        const ver_pad = (sz.cols -| visibleCols(ver)) / 2;
        var k: usize = 0;
        while (k < ver_pad) : (k += 1) try buf.append(a, ' ');
        try buf.print(a, "{s}{s}{s}\r\n", .{ th.dim, ver, th.reset });
    }
    try term.writeAll(buf.items);

    if (term.waitInput(SPLASH_MS) catch false) {
        var key_buf: [8]u8 = undefined;
        _ = readKey(&key_buf) catch {};
    }
    try term.writeAll("\x1b[2J\x1b[H");
}

fn survive(state: *State, what: []const u8, err: anyerror) void {
    log.write("{s} failed: {s} phase={s}", .{ what, @errorName(err), @tagName(state.phase) });
    if (err == error.MpvMissing) return setStatus(state, "libmpv not found: install mpv", .{});
    setStatus(state, "{s} failed: {s} (see log)", .{ what, @errorName(err) });
}

const Key = union(enum) {
    text: []const u8,
    up,
    down,
    left,
    right,
    enter,
    backspace,
    escape,
    tab,
    page_up,
    page_down,
    home,
    end,
    ctrl_c,
    ctrl: u8,
    mouse: Mouse,
    paste: []const u8,
    unknown,
};

const Mouse = struct { button: u16, x: u16, y: u16, press: bool };

const Rect = struct {
    x: usize = 0,
    y: usize = 0,
    w: usize = 0,
    h: usize = 0,

    fn contains(r: Rect, col: usize, row: usize) bool {
        return col >= r.x and col < r.x + r.w and row >= r.y and row < r.y + r.h;
    }
};

const ModeHit = struct {
    x: usize,
    w: usize,
    target: union(enum) { scope: Scope, filter: api.Filter },
};

var paste_buf: [MAX_PASTE]u8 = undefined;
var injected: ?Key = null;

fn readPaste() !Key {
    const end = "\x1b[201~";
    var n: usize = 0;
    var matched: usize = 0;
    while (true) {
        if (!(try term.waitInput(200))) break;
        var one: [1]u8 = undefined;
        if ((try term.read(&one)) == 0) break;
        if (one[0] == end[matched]) {
            matched += 1;
            if (matched == end.len) break;
            continue;
        }
        for (end[0..matched]) |b| {
            if (n < paste_buf.len) paste_buf[n] = b;
            n += 1;
        }
        matched = if (one[0] == end[0]) 1 else 0;
        if (matched == 0) {
            if (n < paste_buf.len) paste_buf[n] = one[0];
            n += 1;
        }
    }
    return Key{ .paste = paste_buf[0..@min(n, paste_buf.len)] };
}

fn readMouse() !Key {
    var buf: [24]u8 = undefined;
    var n: usize = 0;
    while (n < buf.len) {
        if (!(try term.waitInput(20))) return .unknown;
        var one: [1]u8 = undefined;
        if ((try term.read(&one)) == 0) return .unknown;
        if (one[0] == 'M' or one[0] == 'm') {
            var it = std.mem.splitScalar(u8, buf[0..n], ';');
            const b = std.fmt.parseInt(u16, it.next() orelse return .unknown, 10) catch return .unknown;
            const x = std.fmt.parseInt(u16, it.next() orelse return .unknown, 10) catch return .unknown;
            const y = std.fmt.parseInt(u16, it.next() orelse return .unknown, 10) catch return .unknown;
            return Key{ .mouse = .{ .button = b, .x = x, .y = y, .press = one[0] == 'M' } };
        }
        buf[n] = one[0];
        n += 1;
    }
    return .unknown;
}

fn readKey(buf: *[8]u8) !Key {
    var one: [1]u8 = undefined;
    if ((try term.read(&one)) == 0) return .unknown;
    const b = one[0];
    switch (b) {
        0x03, 0x04 => return .ctrl_c,
        0x09 => return .tab,
        0x0a, 0x0d => return .enter,
        0x7f, 0x08 => return .backspace,
        0x1b => return readEscape(buf),
        else => {
            if (b < 0x20) return Key{ .ctrl = b };
            const n_cont: usize = if (b < 0x80) 0 else if (b < 0xC0) 0 else if (b < 0xE0) 1 else if (b < 0xF0) 2 else 3;
            buf[0] = b;
            var i: usize = 1;
            while (i <= n_cont) : (i += 1) {
                var more: [1]u8 = undefined;
                if ((try term.read(&more)) == 0) break;
                buf[i] = more[0];
            }
            return Key{ .text = buf[0 .. n_cont + 1] };
        },
    }
}

fn readEscape(_: *[8]u8) !Key {
    if (!(try term.waitInput(20))) return .escape;
    var c1: [1]u8 = undefined;
    if ((try term.read(&c1)) == 0) return .escape;
    if (c1[0] != '[' and c1[0] != 'O') return .escape;
    if (!(try term.waitInput(20))) return .escape;
    var c2: [1]u8 = undefined;
    if ((try term.read(&c2)) == 0) return .escape;
    if (c2[0] == '<') return readMouse();
    if (c2[0] == '2') {
        var tail: [3]u8 = undefined;
        for (&tail, 0..) |*b, i| {
            if (!(try term.waitInput(20))) return .unknown;
            if ((try term.read(b[0..1])) == 0) return .unknown;
            if (b.* == '~' and i < 2) return .unknown;
        }
        return if (std.mem.eql(u8, &tail, "00~")) readPaste() else .unknown;
    }
    return switch (c2[0]) {
        'A' => .up,
        'B' => .down,
        'C' => .right,
        'D' => .left,
        'H' => .home,
        'F' => .end,
        '5' => blk: {
            var t: [1]u8 = undefined;
            _ = term.read(&t) catch 0;
            break :blk .page_up;
        },
        '6' => blk: {
            var t: [1]u8 = undefined;
            _ = term.read(&t) catch 0;
            break :blk .page_down;
        },
        else => .unknown,
    };
}

fn handleKey(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    state: *State,
) !bool {
    var buf: [8]u8 = undefined;
    const key = if (injected) |k| blk: {
        injected = null;
        break :blk k;
    } else readKey(&buf) catch return true;

    switch (key) {
        .ctrl => |b| switch (b) {
            0x10 => {
                if (state.pl) |p| _ = p.togglePause();
                return true;
            },
            0x0e => {
                try queueAdvance(gpa, arena, io, state, false);
                return true;
            },
            0x13 => {
                if (state.pl) |p| {
                    p.stop();
                    state.now_track = null;
                }
                return true;
            },
            0x01 => {
                if (state.now_track) |t| openPicker(state, t) else state.status = "nothing playing to save";
                return true;
            },
            0x12 => {
                state.repeat = switch (state.repeat) {
                    .off => .track,
                    .track => .queue,
                    .queue => .off,
                };
                state.status = switch (state.repeat) {
                    .off => "repeat: off",
                    .track => "repeat: track",
                    .queue => "repeat: queue",
                };
                return true;
            },
            0x05 => {
                setScope(arena, state, state.scope.next());
                return true;
            },
            0x16 => {
                if (state.vis_view) {
                    state.vis_view = false;
                } else if (state.now_track != null) {
                    state.vis_view = true;
                    state.lyrics_view = false;
                    state.vis_label_at = state.tick;
                } else state.status = "nothing playing to visualize";
                return true;
            },
            0x0b => {
                if (state.lyrics_view) {
                    state.lyrics_view = false;
                } else if (state.now_track != null) {
                    state.lyrics_view = true;
                    state.vis_view = false;
                } else state.status = "nothing playing";
                return true;
            },
            0x19 => {
                state.theme_idx = (state.theme_idx + 1) % theme_mod.all.len;
                state.theme = theme_mod.all[state.theme_idx].theme;
                state.status = theme_mod.all[state.theme_idx].name;
                saveSetting(arena, state, .theme, theme_mod.all[state.theme_idx].name);
                return true;
            },
            else => {},
        },
        else => {},
    }

    if (key == .mouse) return handleMouse(gpa, arena, io, state, key.mouse);
    if (key == .paste) {
        if (state.vis_view or (state.phase != .typing and state.phase != .picker)) return true;
        var fba_buf: [MAX_PASTE * 2]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
        const clean = std.mem.trim(u8, text_mod.sanitize(fba.allocator(), key.paste) catch return true, " ");
        if (clean.len == 0) return true;
        return dispatchPhase(gpa, arena, io, state, .{ .text = clean });
    }
    if (state.vis_view and state.now_track != null) return handleVis(arena, state, key);
    if (state.lyrics_view and state.now_track != null) return handleLyrics(arena, state, key);

    return switch (state.phase) {
        .typing => try handleTyping(gpa, arena, io, state, key),
        .results => try handleResults(gpa, arena, io, state, key),
        .picker => try handlePicker(gpa, state, key),
        .queue => try handleQueue(gpa, arena, io, state, key),
    };
}

fn handleTyping(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    state: *State,
    key: Key,
) !bool {
    var pl_buf: [MAX_PL_ROWS]usize = undefined;
    const pls = matchedPlaylists(state, &pl_buf);
    const total = pls.len + state.local_hits.len + state.suggestions.len;
    const on_playlist = if (state.sel_row) |r| r < pls.len else false;
    if (key != .ctrl) state.pl_del_pending = false;
    switch (key) {
        .ctrl_c => return false,
        .ctrl => |b| switch (b) {
            0x18 => if (state.sel_row) |row| {
                if (on_playlist) {
                    const idx = pls[row];
                    if (state.pl_del_pending) {
                        state.pl_del_pending = false;
                        deletePlaylist(gpa, state, idx);
                    } else {
                        state.pl_del_pending = true;
                        setStatus(state, "^X again to delete {s}", .{state.playlists[idx].name});
                    }
                } else if (selectedSuggestion(state)) |q| {
                    if (state.pl_del_pending) {
                        state.pl_del_pending = false;
                        forgetSearch(gpa, state, q);
                    } else {
                        state.pl_del_pending = true;
                        setStatus(state, "^X again to forget {s}", .{q});
                    }
                }
            },
            0x0C => try openLibrary(gpa, io, state, false),
            0x06 => try openFeeds(gpa, io, state),
            0x11 => openQueue(state),
            0x14 => setFilter(arena, state, switch (state.filter) {
                .all => .songs,
                .songs => if (state.scope == .library) .albums else .videos,
                .videos => .albums,
                .albums => .artists,
                .artists => .all,
            }),
            else => {},
        },
        .escape => {
            state.query.clearRetainingCapacity();
            state.sel_row = null;
            state.last_fetched_len = 0;
            refreshLocalHits(state);
            _ = state.sug_arena.reset(.retain_capacity);
            state.suggestions = try history.match(state.sug_arena.allocator(), state.hist, "", MAX_SUGGESTIONS);
            state.scroll_row = 0;
        },
        .up => if (total > 0) {
            state.sel_row = if (state.sel_row) |i| (if (i == 0) total - 1 else i - 1) else total - 1;
        },
        .down => if (total > 0) {
            state.sel_row = if (state.sel_row) |i| ((i + 1) % total) else 0;
        },
        .tab, .right => {
            if (on_playlist) {
                openPlaylist(state, pls[state.sel_row.?]);
                return true;
            }
            const s = completion(state);
            if (s.len > 0) {
                state.query.clearRetainingCapacity();
                try state.query.appendSlice(gpa, s);
                state.sel_row = null;
                try refreshSuggestionsLocal(state);
            }
        },
        .enter => if (on_playlist)
            openPlaylist(state, pls[state.sel_row.?])
        else if (selectedLocalHit(state)) |hit|
            try playLocalHit(gpa, arena, io, state, hit)
        else
            try runSearch(gpa, io, state),
        .backspace => if (state.query.items.len > 0) {
            popCodepoint(&state.query);
            state.sel_row = null;
            try refreshSuggestionsLocal(state);
        },
        .text => |t| {
            try state.query.appendSlice(gpa, t);
            state.sel_row = null;
            try refreshSuggestionsLocal(state);
        },
        else => {},
    }
    return true;
}

fn handleResults(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    state: *State,
    key: Key,
) !bool {
    const n = state.tracks.len;
    const max_idx = if (n == 0) 0 else n - 1;
    switch (key) {
        .ctrl_c => return false,
        .escape => try resultsBack(gpa, io, state),
        .up => if (state.sel_track > 0) {
            state.sel_track -= 1;
        },
        .down => if (state.sel_track + 1 < n) {
            state.sel_track += 1;
        },
        .left => try resultsBack(gpa, io, state),
        .right => try activateSelected(gpa, arena, io, state),
        .page_down => state.sel_track = @min(state.sel_track + 10, max_idx),
        .page_up => state.sel_track = if (state.sel_track > 10) state.sel_track - 10 else 0,
        .home => state.sel_track = 0,
        .end => state.sel_track = max_idx,
        .enter => try activateSelected(gpa, arena, io, state),
        .ctrl => |b| switch (b) {
            0x06 => state.sel_track = @min(state.sel_track + 10, max_idx),
            0x02 => state.sel_track = if (state.sel_track > 10) state.sel_track - 10 else 0,
            0x0C => try openLibrary(gpa, io, state, state.in_library),
            0x11 => openQueue(state),
            0x18 => if (state.view_pl != null) removeFromPlaylist(gpa, state),
            else => {},
        },
        .text => |t| {
            if (t.len == 1) {
                switch (t[0]) {
                    'j' => if (state.sel_track + 1 < n) {
                        state.sel_track += 1;
                    },
                    'k' => if (state.sel_track > 0) {
                        state.sel_track -= 1;
                    },
                    'h' => try resultsBack(gpa, io, state),
                    'P' => openPicker(state, if (state.tracks.len > 0) state.tracks[state.sel_track] else null),
                    's' => queueShuffle(state),
                    'a' => try queueAdd(state, false),
                    'A' => try queueAdd(state, true),
                    'R' => try startRadio(gpa, arena, io, state),
                    'd' => if (state.view_pl != null) removeFromPlaylist(gpa, state),
                    'l' => try activateSelected(gpa, arena, io, state),
                    'g' => state.sel_track = 0,
                    'G' => state.sel_track = max_idx,
                    else => _ = mediaKey(arena, state, t[0]),
                }
            }
        },
        else => {},
    }
    return true;
}

fn backToTyping(state: *State) void {
    state.phase = .typing;
    state.nav_len = 0;
    state.yt_crumb = "";
    state.in_library = false;
    state.in_feeds = false;
    state.feed_title = "";
    state.lib_artist = "";
    state.lib_album = "";
    if (state.view_pl != null) {
        state.view_pl = null;
        state.tracks = &.{};
    }
    refreshSuggestionsLocal(state) catch {
        state.suggestions = &.{};
    };
    state.status = "";
}

fn reloadHistory(state: *State) void {
    if (state.hist_path.len == 0) return;
    _ = state.hist_arena.reset(.retain_capacity);
    state.hist = history.load(state.hist_arena.allocator(), state.hist_path) catch &.{};
    refreshSuggestionsLocal(state) catch {
        state.suggestions = &.{};
    };
}

fn forgetSearch(gpa: std.mem.Allocator, state: *State, query: []const u8) void {
    if (state.hist_path.len == 0) return;
    var name_buf: [256]u8 = undefined;
    const kept = name_buf[0..@min(query.len, name_buf.len)];
    @memcpy(kept, query[0..kept.len]);

    var tmp = std.heap.ArenaAllocator.init(gpa);
    defer tmp.deinit();
    history.remove(tmp.allocator(), state.hist_path, kept) catch |err| {
        if (err == error.NotFound) {
            state.status = "that one is not in your history";
        } else {
            log.write("history remove failed: {s} query=\"{s}\"", .{ @errorName(err), kept });
            state.status = "history write failed (see log)";
        }
        return;
    };
    reloadHistory(state);
    state.sel_row = null;
    setStatus(state, "forgot {s}", .{kept});
}

fn setStatus(state: *State, comptime fmt: []const u8, args: anytype) void {
    state.status = std.fmt.bufPrint(&state.status_buf, fmt, args) catch "ok";
}

const MAX_PL_ROWS = 64;

fn matchedPlaylists(state: *State, buf: []usize) []usize {
    var n: usize = 0;
    for (state.playlists, 0..) |e, i| {
        if (n >= buf.len) break;
        if (state.query.items.len == 0 or std.ascii.startsWithIgnoreCase(e.name, state.query.items)) {
            buf[n] = i;
            n += 1;
        }
    }
    return buf[0..n];
}

fn selectedSuggestion(state: *State) ?[]const u8 {
    const row = state.sel_row orelse return null;
    var buf: [MAX_PL_ROWS]usize = undefined;
    const pls = matchedPlaylists(state, &buf);
    if (row < pls.len) return null;
    const after_local = pls.len + state.local_hits.len;
    if (row < after_local) return null;
    const i = row - after_local;
    return if (i < state.suggestions.len) state.suggestions[i] else null;
}

fn selectedLocalHit(state: *State) ?usize {
    const row = state.sel_row orelse return null;
    var buf: [MAX_PL_ROWS]usize = undefined;
    const pls = matchedPlaylists(state, &buf);
    if (row < pls.len) return null;
    const i = row - pls.len;
    return if (i < state.local_hits.len) i else null;
}

fn playLocalHit(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, state: *State, idx: usize) !void {
    _ = state.play_arena.reset(.retain_capacity);
    const pa = state.play_arena.allocator();
    var q = try pa.alloc(api.Track, state.local_hits.len);
    for (state.local_hits, 0..) |src, i| q[i] = try cloneTrack(pa, src);
    state.queue = q;
    state.queue_idx = idx;
    try playQueueCurrent(gpa, arena, io, state);
}

fn reloadPlaylists(state: *State) void {
    if (state.pl_path.len == 0) return;
    _ = state.lib_arena.reset(.retain_capacity);
    state.playlists = playlist.load(state.lib_arena.allocator(), state.pl_path) catch &.{};
    state.sel_row = null;
    const viewed = state.view_pl orelse {
        if (state.phase != .results) state.tracks = &.{};
        return;
    };
    if (viewed < state.playlists.len) {
        state.tracks = state.playlists[viewed].tracks;
        if (state.sel_track >= state.tracks.len) state.sel_track = state.tracks.len -| 1;
    } else {
        state.view_pl = null;
        state.tracks = &.{};
        state.phase = .typing;
    }
}

fn openPlaylist(state: *State, idx: usize) void {
    const e = state.playlists[idx];
    if (e.tracks.len == 0) {
        setStatus(state, "{s} is empty", .{e.name});
        return;
    }
    state.view_pl = idx;
    state.tracks = e.tracks;
    state.sel_track = 0;
    state.scroll_track = 0;
    state.phase = .results;
    state.status = "";
}

fn addToPlaylist(gpa: std.mem.Allocator, state: *State, name: []const u8) void {
    const t = state.picker_track orelse return;
    const clean = playlist.cleanName(name);
    if (state.pl_path.len == 0 or clean.len == 0) {
        state.status = "name that playlist first";
        return;
    }
    var name_buf: [96]u8 = undefined;
    const kept = name_buf[0..@min(clean.len, name_buf.len)];
    @memcpy(kept, clean[0..kept.len]);

    var tmp = std.heap.ArenaAllocator.init(gpa);
    defer tmp.deinit();
    playlist.addTrack(tmp.allocator(), state.pl_path, kept, t) catch |err| {
        if (err == error.AlreadyPresent) {
            setStatus(state, "already in {s}", .{kept});
        } else {
            log.write("playlist add failed: {s} name=\"{s}\" video_id={s}", .{ @errorName(err), kept, t.video_id });
            state.status = "playlist save failed (see log)";
        }
        state.phase = state.picker_from;
        return;
    };
    const from = state.picker_from;
    reloadPlaylists(state);
    setStatus(state, "added to {s}", .{kept});
    state.phase = if (from == .results and state.tracks.len == 0) .typing else from;
}

fn removeFromPlaylist(gpa: std.mem.Allocator, state: *State) void {
    const viewed = state.view_pl orelse return;
    if (state.tracks.len == 0 or viewed >= state.playlists.len) return;
    var name_buf: [96]u8 = undefined;
    const src = state.playlists[viewed].name;
    const kept = name_buf[0..@min(src.len, name_buf.len)];
    @memcpy(kept, src[0..kept.len]);

    var tmp = std.heap.ArenaAllocator.init(gpa);
    defer tmp.deinit();
    playlist.removeTrack(tmp.allocator(), state.pl_path, kept, state.sel_track) catch |err| {
        log.write("playlist remove failed: {s} name=\"{s}\" idx={d}", .{ @errorName(err), kept, state.sel_track });
        state.status = "playlist save failed (see log)";
        return;
    };
    reloadPlaylists(state);
    setStatus(state, "removed from {s}", .{kept});
}

fn deletePlaylist(gpa: std.mem.Allocator, state: *State, idx: usize) void {
    if (idx >= state.playlists.len) return;
    var name_buf: [96]u8 = undefined;
    const src = state.playlists[idx].name;
    const kept = name_buf[0..@min(src.len, name_buf.len)];
    @memcpy(kept, src[0..kept.len]);

    var tmp = std.heap.ArenaAllocator.init(gpa);
    defer tmp.deinit();
    playlist.removeList(tmp.allocator(), state.pl_path, kept) catch |err| {
        log.write("playlist delete failed: {s} name=\"{s}\"", .{ @errorName(err), kept });
        state.status = "playlist save failed (see log)";
        return;
    };
    state.view_pl = null;
    reloadPlaylists(state);
    setStatus(state, "deleted {s}", .{kept});
}

fn openPicker(state: *State, track: ?api.Track) void {
    const t = track orelse return;
    if (!t.isPlayable()) {
        state.status = "only songs and videos can be saved";
        return;
    }
    state.picker_track = t;
    state.picker_from = state.phase;
    state.picker_sel = 0;
    state.picker_scroll = 0;
    state.picker_name.clearRetainingCapacity();
    state.phase = .picker;
    state.status = std.fmt.bufPrint(&state.status_buf, "saving: {s} — {s}", .{ t.title, t.artist }) catch "saving…";
}

fn handlePicker(gpa: std.mem.Allocator, state: *State, key: Key) !bool {
    const new_row = state.playlists.len;
    switch (key) {
        .ctrl_c => return false,
        .escape => {
            state.phase = state.picker_from;
            state.status = "cancelled";
        },
        .up => state.picker_sel = if (state.picker_sel == 0) new_row else state.picker_sel - 1,
        .down => state.picker_sel = if (state.picker_sel >= new_row) 0 else state.picker_sel + 1,
        .enter => {
            if (state.picker_sel < state.playlists.len) {
                addToPlaylist(gpa, state, state.playlists[state.picker_sel].name);
            } else {
                addToPlaylist(gpa, state, state.picker_name.items);
            }
        },
        .backspace => {
            state.picker_sel = new_row;
            popCodepoint(&state.picker_name);
        },
        .text => |t| {
            state.picker_sel = new_row;
            try state.picker_name.appendSlice(gpa, t);
        },
        else => {},
    }
    return true;
}

fn lastFetched(state: *const State) []const u8 {
    return state.last_fetched_buf[0..state.last_fetched_len];
}

fn setLastFetched(state: *State, q: []const u8) void {
    state.last_fetched_len = @min(q.len, state.last_fetched_buf.len);
    @memcpy(state.last_fetched_buf[0..state.last_fetched_len], q[0..state.last_fetched_len]);
}

fn ensureIndexCached(state: *State) void {
    if (state.lib_ready or state.music_dir.len == 0 or state.lib_cache_path.len == 0) return;
    const cached = library.loadCache(state.idx_arena.allocator(), state.lib_cache_path);
    if (!cached.matches(state.music_dir)) return;
    state.lib_entries = cached.entries;
    state.lib_ready = true;
}

fn refreshMusicDir(state: *State, arena: std.mem.Allocator) void {
    if (state.config_path.len == 0) return;
    const now = config.loadKey(arena, state.config_path, .music_dir) orelse "";
    if (std.mem.eql(u8, now, state.music_dir)) return;
    state.music_dir = now;
    dropIndexViews(state);
    _ = state.idx_arena.reset(.retain_capacity);
}

fn refreshLocalHits(state: *State) void {
    ensureIndexCached(state);
    _ = state.hit_arena.reset(.retain_capacity);
    state.local_hits = &.{};
    if (!state.scope.wantsLibrary()) return;
    if (!state.lib_ready or state.query.items.len == 0) return;

    const ha = state.hit_arena.allocator();
    const found = library.search(ha, state.lib_entries, state.query.items, MAX_LOCAL_HITS) catch return;
    var rows = ha.alloc(api.Track, found.len) catch return;
    for (found, 0..) |e, i| rows[i] = library.toTrack(e);
    state.local_hits = rows;
}

fn refreshSuggestionsLocal(state: *State) !void {
    refreshLocalHits(state);
    _ = state.sug_arena.reset(.retain_capacity);
    const a = state.sug_arena.allocator();
    const hist_matches = try history.match(a, state.hist, state.query.items, MAX_SUGGESTIONS);
    state.suggestions = try mergeSuggestions(a, state, hist_matches, &.{});
    state.scroll_row = 0;
}

fn mergeSuggestions(
    a: std.mem.Allocator,
    state: *State,
    hist_matches: []const []const u8,
    remote: []const []const u8,
) ![][]const u8 {
    const from_lib: []const []const u8 = if (state.scope.wantsLibrary() and state.lib_ready)
        library.namesMatching(a, state.lib_entries, state.query.items, MAX_LIB_NAMES) catch &.{}
    else
        &.{};

    var out: std.ArrayList([]const u8) = .empty;
    var seen: std.StringHashMap(void) = .init(a);
    for ([_][]const []const u8{ hist_matches, from_lib, remote }) |group| {
        for (group) |sug| {
            if (out.items.len >= MAX_SUGGESTIONS) break;
            if (seen.contains(sug)) continue;
            try seen.put(sug, {});
            try out.append(a, sug);
        }
    }
    return out.toOwnedSlice(a);
}

fn refreshSuggestions(gpa: std.mem.Allocator, io: std.Io, state: *State) !void {
    _ = state.sug_arena.reset(.retain_capacity);
    const a = state.sug_arena.allocator();
    setLastFetched(state, state.query.items);
    const local = try history.match(a, state.hist, state.query.items, MAX_SUGGESTIONS);
    const remote: []const []const u8 = if (state.scope.wantsYoutube())
        suggest.fetch(a, gpa, io, state.query.items, MAX_SUGGESTIONS) catch &.{}
    else
        &.{};
    state.suggestions = try mergeSuggestions(a, state, local, remote);
}

fn runSearch(gpa: std.mem.Allocator, io: std.Io, state: *State) !void {
    const q_src_raw = selectedSuggestion(state) orelse std.mem.trim(u8, state.query.items, " \t");
    if (q_src_raw.len == 0) {
        state.status = "type something first";
        return;
    }
    var q_buf: [256]u8 = undefined;
    const qlen = @min(q_src_raw.len, q_buf.len);
    @memcpy(q_buf[0..qlen], q_src_raw[0..qlen]);
    const q_src = q_buf[0..qlen];

    state.query.clearRetainingCapacity();
    try state.query.appendSlice(gpa, q_src);
    state.sel_row = null;
    state.status = "searching…";
    try draw(gpa, state);

    if (state.scope == .library) return runLibrarySearch(state, q_src);

    const sa = resetSearch(state);

    const page = api.searchPage(sa, gpa, io, q_src, MAX_RESULTS, state.filter) catch |err| {
        log.write("search failed: {s} query=\"{s}\" filter={s}", .{ @errorName(err), q_src, state.filter.label() });
        state.status = switch (err) {
            error.NoResult => "no results",
            else => "search failed (see log)",
        };
        state.tracks = &.{};
        return;
    };

    if (state.hist_path.len > 0) {
        history.append(sa, state.hist_path, q_src) catch {};
        reloadHistory(state);
    }

    state.more = page.more;
    state.tracks = try withMoreRow(sa, page.tracks, page.more);
    state.sel_track = 0;
    state.scroll_track = 0;
    state.phase = .results;
    state.status = "";
}

fn resetSearch(state: *State) std.mem.Allocator {
    state.nav_len = 0;
    state.yt_crumb = "";
    state.more = .none;
    _ = state.search_arena.reset(.retain_capacity);
    return state.search_arena.allocator();
}

fn withMoreRow(a: std.mem.Allocator, rows: []api.Track, more: api.More) ![]api.Track {
    if (more == .none) return rows;
    const out = try a.alloc(api.Track, rows.len + 1);
    @memcpy(out[0..rows.len], rows);
    out[rows.len] = .{ .title = if (more == .songs) "more songs" else "more results", .artist = "", .kind = "More" };
    return out;
}

fn isMoreRow(t: api.Track) bool {
    return std.mem.eql(u8, t.kind, "More") and t.browse_id.len == 0;
}

fn pushNav(state: *State) void {
    if (state.nav_len == MAX_NAV) {
        std.mem.copyForwards(NavFrame, state.nav[0 .. MAX_NAV - 1], state.nav[1..]);
        state.nav_len -= 1;
    }
    state.nav[state.nav_len] = .{
        .tracks = state.tracks,
        .sel = state.sel_track,
        .scroll = state.scroll_track,
        .crumb = state.yt_crumb,
        .more = state.more,
    };
    state.nav_len += 1;
}

fn popNav(state: *State) bool {
    if (state.nav_len == 0) return false;
    state.nav_len -= 1;
    const f = state.nav[state.nav_len];
    state.tracks = f.tracks;
    state.sel_track = f.sel;
    state.scroll_track = f.scroll;
    state.yt_crumb = f.crumb;
    state.more = f.more;
    state.status = "";
    return true;
}

fn resultsBack(gpa: std.mem.Allocator, io: std.Io, state: *State) !void {
    if (popNav(state)) return;
    if (state.in_library) return libraryBack(state);
    if (state.in_feeds) return feedsBack(gpa, io, state);
    backToTyping(state);
}

fn openBrowse(gpa: std.mem.Allocator, io: std.Io, state: *State, t: api.Track) !void {
    setStatus(state, "loading {s}…", .{kindShort(t.kind)});
    try draw(gpa, state);
    const sa = state.search_arena.allocator();
    const page = api.browsePage(sa, gpa, io, t.browse_id) catch |err| {
        log.write("browse failed: {s} browse_id={s} kind={s} title=\"{s}\"", .{ @errorName(err), t.browse_id, t.kind, t.title });
        setStatus(state, "{s} load failed (see log)", .{kindShort(t.kind)});
        return;
    };
    const base = if (state.yt_crumb.len > 0) state.yt_crumb else std.mem.trim(u8, state.query.items, " \t");
    const crumb = try std.fmt.allocPrint(sa, "{s} › {s}", .{ base, t.title });
    const rows = try withMoreRow(sa, page.tracks, page.more);
    pushNav(state);
    state.yt_crumb = crumb;
    state.more = page.more;
    state.tracks = rows;
    state.sel_track = 0;
    state.scroll_track = 0;
    state.status = "";
}

fn loadMore(gpa: std.mem.Allocator, io: std.Io, state: *State) !void {
    if (state.more == .none) return;
    state.status = "loading more…";
    try draw(gpa, state);
    const sa = state.search_arena.allocator();
    const page = api.morePage(sa, gpa, io, state.more, MAX_RESULTS) catch |err| {
        log.write("load more failed: {s} kind={s}", .{ @errorName(err), @tagName(state.more) });
        state.status = switch (err) {
            error.NoResult => "no more results",
            else => "load more failed (see log)",
        };
        return;
    };
    const shown = if (state.tracks.len > 0 and isMoreRow(state.tracks[state.tracks.len - 1]))
        state.tracks[0 .. state.tracks.len - 1]
    else
        state.tracks;
    const merged = try api.merge(sa, shown, page.tracks);
    state.more = page.more;
    state.tracks = try withMoreRow(sa, merged, page.more);
    state.sel_track = @min(shown.len, state.tracks.len -| 1);
    setStatus(state, "+{d} · {d} shown", .{ merged.len - shown.len, merged.len });
}

fn runLibrarySearch(state: *State, query: []const u8) !void {
    ensureIndexCached(state);
    if (!state.lib_ready) {
        state.status = if (state.music_dir.len == 0)
            "no music_dir set — try: hum library dir ~/Music"
        else
            "library not scanned yet — ^L to scan";
        return;
    }

    const sa = resetSearch(state);

    const rows: []api.Track = switch (state.filter) {
        .albums => blk: {
            const albums = library.albumsMatching(sa, state.lib_entries, query, MAX_RESULTS) catch &.{};
            var r = try sa.alloc(api.Track, albums.len);
            for (albums, 0..) |al, i| r[i] = .{
                .source = .local,
                .browse_id = al.album,
                .title = al.album,
                .artist = al.artist,
                .kind = "Album",
            };
            break :blk r;
        },
        .artists => blk: {
            const names = library.artistsMatching(sa, state.lib_entries, query, MAX_RESULTS) catch &.{};
            var r = try sa.alloc(api.Track, names.len);
            for (names, 0..) |name, i| {
                var count: usize = 0;
                for (state.lib_entries) |e| {
                    if (std.ascii.eqlIgnoreCase(e.artist, name)) count += 1;
                }
                r[i] = .{
                    .source = .local,
                    .browse_id = name,
                    .title = name,
                    .artist = try std.fmt.allocPrint(sa, "{d} track{s}", .{ count, if (count == 1) "" else "s" }),
                    .kind = "Artist",
                };
            }
            break :blk r;
        },
        else => blk: {
            const found = library.search(sa, state.lib_entries, query, MAX_RESULTS) catch &.{};
            var r = try sa.alloc(api.Track, found.len);
            for (found, 0..) |e, i| r[i] = library.toTrack(e);
            break :blk r;
        },
    };
    if (rows.len == 0) {
        state.status = "no local matches";
        state.tracks = &.{};
        return;
    }

    if (state.hist_path.len > 0) {
        history.append(sa, state.hist_path, query) catch {};
        reloadHistory(state);
    }

    state.tracks = rows;
    state.sel_track = 0;
    state.scroll_track = 0;
    state.in_library = false;
    state.phase = .results;
    setStatus(state, "{d} local {s}", .{ rows.len, if (rows.len == 1) "match" else "matches" });
}

fn mediaKey(arena: std.mem.Allocator, state: *State, ch: u8) bool {
    const p = state.pl orelse return false;
    switch (ch) {
        ' ' => _ = p.togglePause(),
        '[' => p.seekRelative(-SEEK_SHORT_S),
        ']' => p.seekRelative(SEEK_SHORT_S),
        '{' => p.seekRelative(-SEEK_LONG_S),
        '}' => p.seekRelative(SEEK_LONG_S),
        '-', '_' => {
            state.volume = p.nudgeVolume(-VOLUME_STEP);
            persistVolume(arena, state);
        },
        '=', '+' => {
            state.volume = p.nudgeVolume(VOLUME_STEP);
            persistVolume(arena, state);
        },
        'm' => _ = p.toggleMute(),
        else => return false,
    }
    return true;
}

fn handleLyrics(arena: std.mem.Allocator, state: *State, key: Key) bool {
    switch (key) {
        .ctrl_c => return false,
        .escape => state.lyrics_view = false,
        .up => lyricsScroll(state, -1),
        .down => lyricsScroll(state, 1),
        .page_up => lyricsScroll(state, -10),
        .page_down => lyricsScroll(state, 10),
        .text => |t| if (t.len == 1) switch (t[0]) {
            'k' => lyricsScroll(state, -1),
            'j' => lyricsScroll(state, 1),
            'f' => state.lyrics_manual = false,
            'q' => state.lyrics_view = false,
            else => _ = mediaKey(arena, state, t[0]),
        },
        else => {},
    }
    return true;
}

fn lyricsScroll(state: *State, by: isize) void {
    state.lyrics_manual = true;
    state.lyrics_scroll = if (by < 0) state.lyrics_scroll -| @abs(by) else state.lyrics_scroll + @abs(by);
}

fn syncLyrics(gpa: std.mem.Allocator, io: std.Io, state: *State) void {
    if (!state.lyrics_view) return;
    const t = state.now_track orelse return;
    if (state.lyrics_job) |j| {
        if (j.matches(t)) return;
        j.release();
        state.lyrics_job = null;
    }
    state.lyrics_scroll = 0;
    state.lyrics_manual = false;
    state.lyrics_job = api.LyricsJob.start(gpa, io, t) catch null;
}

fn drawLyricsView(gpa: std.mem.Allocator, state: *State, width: usize, height: usize) !void {
    const need: usize = width * height * 16 + 4096;
    if (state.draw_buf.capacity < need) try state.draw_buf.ensureTotalCapacity(gpa, need);
    state.draw_buf.clearRetainingCapacity();
    var w: std.Io.Writer = .fixed(state.draw_buf.allocatedSlice());
    const th = state.theme;
    try w.writeAll("\x1b[?2026h\x1b[H");
    if (width < 30 or height < 10) {
        try w.print("\x1b[2J\x1b[{d};1H{s}too small{s}\x1b[?2026l", .{ height / 2, th.dim, th.reset });
        return term.writeAll(w.buffered());
    }

    const inner = width - 2;
    const np_rows: usize = if (height >= 16) 5 else 4;
    const body_h = height - np_rows - 1 - 2;
    const text_w = inner - 2;
    try boxTop(&w, th, inner, " ♫ hum · lyrics ");
    state.mode_row = null;
    state.vis_rect = .{};
    state.panel_rect = .{};

    const t = state.now_track.?;
    const job = state.lyrics_job;
    const body: []const u8 = blk: {
        const j = job orelse break :blk "loading lyrics…";
        if (!j.matches(t) or !j.ready()) break :blk "loading lyrics…";
        if (j.result()) |txt| break :blk txt;
        break :blk if (j.err == error.NoLyrics or j.err == error.NoResult) "no lyrics for this one" else "lyrics failed (see log)";
    };

    var total: usize = 0;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |line| total += wrapCount(line, text_w);
    const max_scroll = total -| body_h;
    if (!state.lyrics_manual) {
        const p = state.pl;
        const pos = if (p) |pl| pl.timePos() orelse 0 else 0;
        const dur = if (p) |pl| pl.duration() orelse 0 else 0;
        const frac = if (dur > 0) std.math.clamp(pos / dur, 0, 1) else 0;
        const at: usize = @intFromFloat(frac * @as(f64, @floatFromInt(total)));
        state.lyrics_scroll = at -| body_h / 3;
    }
    state.lyrics_scroll = @min(state.lyrics_scroll, max_scroll);

    var row: usize = 0;
    var skip = state.lyrics_scroll;
    it = std.mem.splitScalar(u8, body, '\n');
    outer: while (it.next()) |line| {
        var rest = line;
        const muted = std.mem.startsWith(u8, line, "Source: ");
        while (true) {
            const piece = truncateCols(rest, text_w);
            rest = rest[piece.len..];
            if (skip > 0) {
                skip -= 1;
            } else {
                if (row == body_h) break :outer;
                const cols = visibleCols(piece);
                const pad = (text_w - cols) / 2;
                try w.print("{s}│{s} ", .{ th.accent, th.reset });
                try w.splatByteAll(' ', pad);
                try w.print("{s}{s}{s}", .{ if (muted) th.dim else "", piece, th.reset });
                try w.splatByteAll(' ', text_w - cols - pad);
                try w.print(" {s}│{s}\r\n", .{ th.accent, th.reset });
                row += 1;
            }
            if (rest.len == 0 or piece.len == 0) break;
        }
    }
    while (row < body_h) : (row += 1) {
        try w.print("{s}│{s}", .{ th.accent, th.reset });
        try w.splatByteAll(' ', inner);
        try w.print("{s}│{s}\r\n", .{ th.accent, th.reset });
    }
    try boxBottom(&w, th, inner);
    state.np_top = height - np_rows - 1;
    try drawNowPlaying(gpa, &w, th, inner, state, np_rows, false);
    const hint = if (state.lyrics_manual) "j/k scroll · f follow · ^K/esc back · ␣ pause · -/= vol" else "j/k scroll · ^K/esc back · ␣ pause · -/= vol · [/] seek";
    try drawHint(&w, th, state, hint, width, height);
    try w.writeAll("\x1b[J\x1b[?2026l");
    try term.writeAll(w.buffered());
}

fn wrapCount(line: []const u8, cols: usize) usize {
    var n: usize = 0;
    var rest = line;
    while (true) {
        n += 1;
        const piece = truncateCols(rest, cols);
        rest = rest[piece.len..];
        if (rest.len == 0 or piece.len == 0) return n;
    }
}

fn handleVis(arena: std.mem.Allocator, state: *State, key: Key) bool {
    switch (key) {
        .ctrl_c => return false,
        .escape => state.vis_view = false,
        .up => _ = mediaKey(arena, state, '='),
        .down => _ = mediaKey(arena, state, '-'),
        .left => _ = mediaKey(arena, state, '['),
        .right => _ = mediaKey(arena, state, ']'),
        .text => |t| if (t.len == 1) switch (t[0]) {
            'v' => cycleVis(arena, state, 1),
            'V' => cycleVis(arena, state, -1),
            else => _ = mediaKey(arena, state, t[0]),
        },
        else => {},
    }
    return true;
}

fn setScope(arena: std.mem.Allocator, state: *State, scope: Scope) void {
    state.scope = scope;
    if (scope == .library and state.filter == .videos) setFilter(arena, state, .all);
    if (scope == .library and state.music_dir.len == 0) {
        state.status = "search: library — but no music_dir set (hum library dir ~/Music)";
    } else {
        setStatus(state, "search: {s}", .{scope.label()});
    }
    refreshSuggestionsLocal(state) catch {};
    state.last_fetched_len = 0;
    saveSetting(arena, state, .scope, scope.label());
}

fn setFilter(arena: std.mem.Allocator, state: *State, filter: api.Filter) void {
    state.filter = if (state.scope == .library and filter == .videos) .all else filter;
    state.status = state.filter.label();
    if (state.scope == .library) refreshLocalHits(state);
    saveSetting(arena, state, .filter, state.filter.label());
}

fn dispatchPhase(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, state: *State, key: Key) !bool {
    return switch (state.phase) {
        .typing => try handleTyping(gpa, arena, io, state, key),
        .results => try handleResults(gpa, arena, io, state, key),
        .picker => try handlePicker(gpa, state, key),
        .queue => try handleQueue(gpa, arena, io, state, key),
    };
}

fn handleMouse(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, state: *State, m: Mouse) !bool {
    const base = m.button & ~@as(u16, 4 | 8 | 16);
    const row: usize = m.y -| 1;
    const col: usize = m.x -| 1;
    const vis_on = state.vis_view and state.now_track != null;

    if (state.lyrics_view and state.now_track != null) {
        if (base == 64 or base == 65) {
            lyricsScroll(state, if (base == 64) -3 else 3);
            return true;
        }
        if (row < state.np_top) return true;
    }

    if (base == 64 or base == 65) {
        const up = base == 64;
        if (state.np_label_cols > 0 and row >= state.np_top and row < state.hint_row and (!state.np_compact or row == state.np_top)) {
            _ = mediaKey(arena, state, if (up) '=' else '-');
        } else if (vis_on and state.panel_rect.contains(col, row)) {
            const first = panelFirst(state);
            state.panel_top = if (up) first -| 1 else @min(first + 1, state.queue.len -| 1);
        } else if (vis_on) {
            _ = mediaKey(arena, state, if (up) '=' else '-');
        } else for (0..WHEEL_ROWS) |_| {
            if (!try dispatchPhase(gpa, arena, io, state, if (up) .up else .down)) return false;
        }
        return true;
    }

    if (!m.press) return mouseRelease(gpa, arena, io, state, col, row);
    state.drag_from = null;

    if (base == 0 and state.hint.len > 0 and row == state.hint_row) {
        injected = hintKeyAt(state.hint, col);
        return true;
    }
    if (base == 0 and state.np_label_cols > 0) {
        if (row == state.np_top and col >= 2 and col < 2 + state.np_label_cols) {
            injected = .{ .ctrl = 0x10 };
            return true;
        }
        if ((state.np_compact and row == state.np_top and col >= 4) or
            (!state.np_compact and row == state.np_top + 1) or
            (state.np_arc_row != null and row == state.np_arc_row.?))
        {
            injected = .{ .ctrl = 0x16 };
            return true;
        }
        if (state.np_next_row != null and row == state.np_next_row.?) {
            injected = .{ .ctrl = 0x0e };
            return true;
        }
        if (state.np_vol_x > 0 and row == state.np_top + 2 and col >= state.np_vol_x and col < state.np_vol_x + 10) {
            if (state.pl) |p| {
                if (p.isMuted()) _ = p.toggleMute();
                p.setVolume(@floatFromInt((col - state.np_vol_x + 1) * 10));
                state.volume = p.volume();
                persistVolume(arena, state);
            }
            return true;
        }
    }

    if (state.now_track != null and state.np_bar_cols > 0 and row == state.np_top + 2 and col >= 2 and col < 2 + state.np_bar_cols) {
        if (base == 0) if (state.pl) |p| p.seekPercent(@as(f64, @floatFromInt(col - 2)) * 100.0 / @as(f64, @floatFromInt(state.np_bar_cols)));
        return true;
    }
    if (vis_on) {
        if (state.vis_rect.contains(col, row)) {
            if (base == 0) cycleVis(arena, state, 1) else if (base == 2) cycleVis(arena, state, -1);
        } else if (base == 0) {
            state.drag_from = panelIndexAt(state, col, row);
        }
        return true;
    }
    if (base != 0) return true;

    if (state.mode_row) |mr| if (row == mr) {
        for (state.mode_hits[0..state.mode_hit_len]) |hit| {
            if (col >= hit.x and col < hit.x + hit.w) switch (hit.target) {
                .scope => |sc| setScope(arena, state, sc),
                .filter => |f| setFilter(arena, state, f),
            };
        }
        return true;
    };
    if (row < state.body_top or row >= state.body_top + state.body_rows) return true;
    const r = row - state.body_top;

    switch (state.phase) {
        .typing => {
            const idx = state.scroll_row + r;
            if (idx >= typingRowCount(state)) return true;
            if (state.sel_row == idx) return dispatchPhase(gpa, arena, io, state, .enter);
            state.sel_row = idx;
        },
        .results => {
            const idx = state.scroll_track + r;
            if (idx >= state.tracks.len) return true;
            if (state.sel_track == idx) return dispatchPhase(gpa, arena, io, state, .enter);
            state.sel_track = idx;
        },
        .queue => {
            const idx = state.queue_scroll + r;
            if (idx < state.queue.len) state.drag_from = idx;
        },
        .picker => {
            const idx = state.picker_scroll + r;
            if (idx > state.playlists.len) return true;
            if (state.picker_sel == idx) return dispatchPhase(gpa, arena, io, state, .enter);
            state.picker_sel = idx;
        },
    }
    return true;
}

fn mouseRelease(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, state: *State, col: usize, row: usize) !bool {
    const from = state.drag_from orelse return true;
    state.drag_from = null;
    if (state.vis_view and state.now_track != null) {
        const to = panelIndexAt(state, col, row) orelse return true;
        if (to != from) {
            queueMove(state, from, to);
            return true;
        }
        state.queue_idx = from;
        try playQueueCurrent(gpa, arena, io, state);
        return true;
    }
    if (state.phase != .queue or row < state.body_top or row >= state.body_top + state.body_rows) return true;
    const to = state.queue_scroll + (row - state.body_top);
    if (to >= state.queue.len) return true;
    if (to != from) {
        queueMove(state, from, to);
        return true;
    }
    if (state.queue_sel == to) return dispatchPhase(gpa, arena, io, state, .enter);
    state.queue_sel = to;
    return true;
}

fn panelFirst(state: *const State) usize {
    return @min(state.panel_top orelse state.queue_idx, state.queue.len -| 1);
}

fn panelIndexAt(state: *const State, col: usize, row: usize) ?usize {
    if (!state.panel_rect.contains(col, row)) return null;
    const r = row - state.panel_rect.y;
    if (r == 0) return null;
    const qi = panelFirst(state) + (r - 1) / 2;
    return if (qi < state.queue.len) qi else null;
}

fn typingRowCount(state: *State) usize {
    var pl_buf: [MAX_PL_ROWS]usize = undefined;
    return matchedPlaylists(state, &pl_buf).len + state.local_hits.len + state.suggestions.len;
}

fn cycleVis(arena: std.mem.Allocator, state: *State, dir: i2) void {
    const n = vis.count(state.flipbooks);
    const from = shownVis(state, coverArt(state));
    state.vis_idx = if (dir > 0) (from + 1) % n else (state.vis_idx + n - 1) % n;
    saveSetting(arena, state, .visualizer, vis.name(state.vis_idx, state.flipbooks));
    state.vis_label_at = state.tick;
}

fn loadFlipbooks(arena: std.mem.Allocator, io: std.Io, config_path: []const u8) []const vis.Flipbook {
    const base = std.fs.path.dirname(config_path) orelse return &.{};
    const dir_path = std.fmt.allocPrint(arena, "{s}/visualizers", .{base}) catch return &.{};
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);

    var out: std.ArrayList(vis.Flipbook) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (out.items.len >= MAX_FLIPBOOKS) break;
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".vis")) continue;
        const full = std.fmt.allocPrint(arena, "{s}/{s}", .{ dir_path, entry.name }) catch continue;
        const bytes = fsutil.readCappedAlloc(arena, full, vis.MAX_FILE_BYTES) orelse continue;
        const stem = entry.name[0 .. entry.name.len - ".vis".len];
        const fb = vis.parseFlipbook(arena, bytes, stem) orelse {
            log.write("visualizer {s}: no frames found, skipped", .{entry.name});
            continue;
        };
        if (vis.indexOf(fb.name, out.items) != null) continue;
        out.append(arena, fb) catch break;
    }
    return out.toOwnedSlice(arena) catch &.{};
}

fn persistVolume(arena: std.mem.Allocator, state: *State) void {
    var buf: [16]u8 = undefined;
    saveSetting(arena, state, .volume, std.fmt.bufPrint(&buf, "{d:.0}", .{state.volume}) catch return);
}

fn saveSetting(arena: std.mem.Allocator, state: *State, key: config.Key, value: []const u8) void {
    if (state.config_path.len == 0) return;
    config.saveKey(arena, state.config_path, key, value) catch |err| log.write("config: saving {s} failed: {s}", .{ @tagName(key), @errorName(err) });
}

fn ensurePlayer(gpa: std.mem.Allocator, state: *State) !*player.Player {
    if (state.pl) |p| return p;
    const p = try gpa.create(player.Player);
    errdefer gpa.destroy(p);
    p.* = try player.Player.init(state.pl_opts);
    p.setVolume(state.volume);
    state.pl = p;
    return p;
}

fn activateSelected(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, state: *State) !void {
    if (state.tracks.len == 0) return;
    const t = state.tracks[state.sel_track];
    if (t.isPlayable()) {
        _ = state.play_arena.reset(.retain_capacity);
        const pa = state.play_arena.allocator();
        var q: std.ArrayList(api.Track) = .empty;
        for (state.tracks, 0..) |src, i| if (src.isPlayable()) {
            if (i == state.sel_track) state.queue_idx = q.items.len;
            try q.append(pa, try cloneTrack(pa, src));
        };
        state.queue = q.items;
        try playQueueCurrent(gpa, arena, io, state);
        return;
    }
    if (std.mem.eql(u8, t.kind, "Feed")) {
        return openFeedEpisodes(gpa, io, state, t.browse_id, t.title);
    }
    if (t.source == .local) {
        if (std.mem.eql(u8, t.kind, "Artist")) {
            state.lib_artist = t.browse_id;
            state.lib_album = "";
            return showAlbums(state);
        }
        if (std.mem.eql(u8, t.kind, "Album")) {
            state.lib_album = t.browse_id;
            if (state.lib_artist.len == 0) state.lib_artist = t.artist;
            return showTracks(state);
        }
    }
    if (t.browse_id.len > 0) return openBrowse(gpa, io, state, t);
    if (isMoreRow(t)) return loadMore(gpa, io, state);
    state.status = "no playable target";
}

// ------------------------------------------------------------------ library

const ScanCtx = struct {
    state: *State,
    gpa: std.mem.Allocator,

    fn tick(ctx: *anyopaque, scanned: usize) bool {
        const self: *ScanCtx = @ptrCast(@alignCast(ctx));
        self.state.scanning = true;
        self.state.scan_count = scanned;
        setStatus(self.state, "scanning… {d} files · any key to stop", .{scanned});
        draw(self.gpa, self.state) catch {};
        const pressed = term.waitInput(0) catch false;
        if (!pressed) return true;
        var buf: [8]u8 = undefined;
        _ = readKey(&buf) catch {};
        return false;
    }
};

fn dropIndexViews(state: *State) void {
    if (state.in_library) {
        state.tracks = &.{};
        state.sel_track = 0;
        state.scroll_track = 0;
    }
    state.lib_artist = "";
    state.lib_album = "";
    state.local_hits = &.{};
    _ = state.hit_arena.reset(.retain_capacity);
    state.lib_entries = &.{};
    state.lib_ready = false;
}

fn ensureIndex(gpa: std.mem.Allocator, io: std.Io, state: *State, force: bool) bool {
    if (state.lib_ready and !force) return true;

    if (state.music_dir.len == 0) {
        state.status = "no music_dir set — try: hum library dir ~/Music";
        return false;
    }
    if (force) {
        dropIndexViews(state);
        _ = state.idx_arena.reset(.retain_capacity);
    }

    const ia = state.idx_arena.allocator();
    const from_disk: library.Cached = if (state.lib_cache_path.len > 0)
        library.loadCache(ia, state.lib_cache_path)
    else
        .{};
    const cached: []library.Entry = if (from_disk.matches(state.music_dir)) from_disk.entries else &.{};

    if (!force and cached.len > 0) {
        state.lib_entries = cached;
        state.lib_ready = true;
        return true;
    }

    const env = state.env orelse return false;
    const dirs = library.roots(ia, env, state.music_dir) catch return false;
    if (dirs.len == 0) {
        state.status = "music_dir is empty — try: hum library dir ~/Music";
        return false;
    }

    var ctx: ScanCtx = .{ .state = state, .gpa = gpa };
    state.scanning = true;
    state.scan_count = 0;
    defer state.scanning = false;
    const res = library.scan(ia, io, dirs, cached, .{ .ctx = &ctx, .on = ScanCtx.tick }) catch |err| {
        survive(state, "library scan", err);
        return false;
    };
    state.lib_entries = res.entries;
    state.lib_ready = res.complete;
    if (res.complete and state.lib_cache_path.len > 0) {
        library.saveCache(ia, state.lib_cache_path, state.music_dir, res.entries) catch {};
    }
    return true;
}

fn openLibrary(gpa: std.mem.Allocator, io: std.Io, state: *State, rescan: bool) !void {
    refreshMusicDir(state, state.search_arena.allocator());
    if (!ensureIndex(gpa, io, state, rescan)) return;
    if (state.lib_entries.len == 0) {
        state.status = "library empty — nothing playable under music_dir";
        return;
    }
    state.lib_artist = "";
    state.lib_album = "";
    const partial = !state.lib_ready;
    try showArtists(state);
    if (partial) {
        setStatus(state, "scan stopped · {d} files so far · ^L to finish", .{state.lib_entries.len});
    }
}

fn enterLibraryRows(state: *State, rows: []api.Track) void {
    state.phase = .results;
    state.in_library = true;
    state.view_pl = null;
    state.tracks = rows;
    state.sel_track = 0;
    state.scroll_track = 0;
}

fn showArtists(state: *State) !void {
    const sa = resetSearch(state);

    const names = try library.artistsOf(sa, state.lib_entries);
    var rows = try sa.alloc(api.Track, names.len);
    for (names, 0..) |name, i| {
        var count: usize = 0;
        for (state.lib_entries) |e| {
            if (std.ascii.eqlIgnoreCase(e.artist, name)) count += 1;
        }
        rows[i] = .{
            .source = .local,
            .browse_id = name,
            .title = name,
            .artist = try std.fmt.allocPrint(sa, "{d} track{s}", .{ count, if (count == 1) "" else "s" }),
            .kind = "Artist",
        };
    }
    enterLibraryRows(state, rows);
    state.status = "";
}

fn showAlbums(state: *State) !void {
    const artist = state.lib_artist;
    const sa = resetSearch(state);

    const albums = try library.albumsOf(sa, state.lib_entries, artist);
    var rows = try sa.alloc(api.Track, albums.len);
    for (albums, 0..) |album, i| {
        rows[i] = .{
            .source = .local,
            .browse_id = album,
            .title = album,
            .artist = artist,
            .kind = "Album",
        };
    }
    enterLibraryRows(state, rows);
    state.status = "";
}

fn showTracks(state: *State) !void {
    const artist = state.lib_artist;
    const album = state.lib_album;
    const sa = resetSearch(state);

    const found = try library.tracksOf(sa, state.lib_entries, artist, album);
    var rows = try sa.alloc(api.Track, found.len);
    for (found, 0..) |e, i| rows[i] = library.toTrack(e);

    enterLibraryRows(state, rows);
    state.status = "";
}

fn libraryBack(state: *State) !void {
    if (state.lib_album.len > 0) {
        state.lib_album = "";
        return showAlbums(state);
    }
    if (state.lib_artist.len > 0) {
        state.lib_artist = "";
        return showArtists(state);
    }
    backToTyping(state);
}

fn libraryCrumb(state: *State, buf: []u8) []const u8 {
    if (state.lib_album.len > 0) {
        return std.fmt.bufPrint(buf, "library · {s} · {s}", .{ state.lib_artist, state.lib_album }) catch "library";
    }
    if (state.lib_artist.len > 0) {
        return std.fmt.bufPrint(buf, "library · {s}", .{state.lib_artist}) catch "library";
    }
    return "library";
}

// ------------------------------------------------------------------ podcasts

fn openFeeds(gpa: std.mem.Allocator, io: std.Io, state: *State) !void {
    _ = gpa;
    _ = io;
    if (state.feeds_path.len == 0) {
        state.status = "no data dir for feeds";
        return;
    }
    const sa = resetSearch(state);

    const subs = feed.loadSubs(sa, state.feeds_path);
    if (subs.len == 0) {
        state.status = "no subscriptions — add one with: hum feeds add <url>";
        return;
    }
    var rows = try sa.alloc(api.Track, subs.len);
    for (subs, 0..) |sub, i| rows[i] = .{
        .source = .url,
        .browse_id = sub.url,
        .title = if (sub.title.len > 0) sub.title else sub.url,
        .artist = hostOf(sub.url),
        .kind = "Feed",
    };

    state.phase = .results;
    state.in_feeds = true;
    state.in_library = false;
    state.view_pl = null;
    state.feed_title = "";
    state.tracks = rows;
    state.sel_track = 0;
    state.scroll_track = 0;
    state.status = "";
}

fn openFeedEpisodes(gpa: std.mem.Allocator, io: std.Io, state: *State, url: []const u8, title: []const u8) !void {
    state.status = "fetching episodes…";
    try draw(gpa, state);

    const body = feed.fetch(gpa, io, url) catch |err| {
        log.write("feed fetch failed: {s} url={s}", .{ @errorName(err), url });
        state.status = "could not fetch that feed (see log)";
        return;
    };
    defer gpa.free(body);

    const sa = resetSearch(state);
    const kept_title = sa.dupe(u8, title) catch title;

    const parsed = feed.parse(sa, body) orelse {
        state.status = "that feed did not parse";
        return;
    };
    if (parsed.episodes.len == 0) {
        state.status = "no playable episodes in that feed";
        return;
    }
    var rows = try sa.alloc(api.Track, parsed.episodes.len);
    for (parsed.episodes, 0..) |ep, i| rows[i] = feed.toTrack(ep, kept_title);

    state.feed_title = kept_title;
    state.tracks = rows;
    state.sel_track = 0;
    state.scroll_track = 0;
    setStatus(state, "{d} episode{s}", .{ rows.len, if (rows.len == 1) "" else "s" });
}

fn hostOf(url: []const u8) []const u8 {
    const after = if (std.mem.indexOf(u8, url, "://")) |i| url[i + 3 ..] else url;
    const end = std.mem.indexOfScalar(u8, after, '/') orelse after.len;
    return after[0..end];
}

fn feedsBack(gpa: std.mem.Allocator, io: std.Io, state: *State) !void {
    if (state.feed_title.len > 0) {
        state.feed_title = "";
        return openFeeds(gpa, io, state);
    }
    backToTyping(state);
}

// -------------------------------------------------------------------- queue

fn openQueue(state: *State) void {
    if (state.queue.len == 0) {
        state.status = "queue is empty";
        return;
    }
    state.queue_from = state.phase;
    state.phase = .queue;
    state.queue_sel = state.queue_idx;
    state.status = "";
}

fn queueAdd(state: *State, play_next: bool) !void {
    if (state.tracks.len == 0) return;
    const t = state.tracks[state.sel_track];
    if (!t.isPlayable()) {
        state.status = "that row has nothing to queue";
        return;
    }
    const pa = state.play_arena.allocator();
    const copy = try cloneTrack(pa, t);

    var grown = try pa.alloc(api.Track, state.queue.len + 1);
    const at = if (play_next and state.queue.len > 0) @min(state.queue_idx + 1, state.queue.len) else state.queue.len;
    @memcpy(grown[0..at], state.queue[0..at]);
    grown[at] = copy;
    @memcpy(grown[at + 1 ..], state.queue[at..]);
    state.queue = grown;
    if (at <= state.queue_idx and state.queue.len > 1 and !play_next) state.queue_idx += 1;

    setStatus(state, "queued {s}{s}", .{ if (play_next) "next: " else "", t.title });
}

fn queueMove(state: *State, from: usize, to: usize) void {
    const q = state.queue;
    if (from >= q.len or to >= q.len or from == to) return;
    const t = q[from];
    if (from < to) {
        std.mem.copyForwards(api.Track, q[from..to], q[from + 1 .. to + 1]);
    } else {
        std.mem.copyBackwards(api.Track, q[to + 1 .. from + 1], q[to..from]);
    }
    q[to] = t;
    const qi = state.queue_idx;
    if (qi == from) {
        state.queue_idx = to;
    } else if (from < qi and qi <= to) {
        state.queue_idx = qi - 1;
    } else if (to <= qi and qi < from) {
        state.queue_idx = qi + 1;
    }
    state.queue_sel = to;
}

fn queueShuffle(state: *State) void {
    if (state.queue.len < 3) {
        state.status = "not enough queued to shuffle";
        return;
    }
    var stack_marker: u8 = 0;
    shuffle_salt +%= 1;
    var seed: u64 = @intFromPtr(&stack_marker);
    seed ^= state.tick *% 0x9E3779B97F4A7C15;
    seed ^= shuffle_salt *% 0xBF58476D1CE4E5B9;
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();

    var i = state.queue.len - 1;
    const first = state.queue_idx + 1;
    while (i > first) : (i -= 1) {
        const j = first + rand.uintLessThan(usize, i - first + 1);
        const tmp = state.queue[i];
        state.queue[i] = state.queue[j];
        state.queue[j] = tmp;
    }
    setStatus(state, "shuffled {d} upcoming", .{state.queue.len -| first});
}

fn queueRemove(state: *State, idx: usize) void {
    if (idx >= state.queue.len) return;
    var i = idx;
    while (i + 1 < state.queue.len) : (i += 1) state.queue[i] = state.queue[i + 1];
    state.queue = state.queue[0 .. state.queue.len - 1];

    if (state.queue.len == 0) {
        state.queue_idx = 0;
        state.queue_sel = 0;
        state.phase = state.queue_from;
        state.status = "queue emptied";
        return;
    }
    if (idx < state.queue_idx) state.queue_idx -= 1;
    if (state.queue_sel >= state.queue.len) state.queue_sel = state.queue.len - 1;
}

fn handleQueue(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    state: *State,
    key: Key,
) !bool {
    const n = state.queue.len;
    const max_idx = if (n == 0) 0 else n - 1;
    switch (key) {
        .ctrl_c => return false,
        .escape, .left => state.phase = state.queue_from,
        .up => if (state.queue_sel > 0) {
            state.queue_sel -= 1;
        },
        .down => if (state.queue_sel + 1 < n) {
            state.queue_sel += 1;
        },
        .home => state.queue_sel = 0,
        .end => state.queue_sel = max_idx,
        .page_up => state.queue_sel = if (state.queue_sel > 10) state.queue_sel - 10 else 0,
        .page_down => state.queue_sel = @min(state.queue_sel + 10, max_idx),
        .enter, .right => if (n > 0) {
            state.queue_idx = state.queue_sel;
            try playQueueCurrent(gpa, arena, io, state);
        },
        .ctrl => |b| switch (b) {
            0x11 => state.phase = state.queue_from,
            else => {},
        },
        .text => |t| if (t.len == 1) switch (t[0]) {
            'j' => if (state.queue_sel + 1 < n) {
                state.queue_sel += 1;
            },
            'k' => if (state.queue_sel > 0) {
                state.queue_sel -= 1;
            },
            'J' => if (state.queue_sel + 1 < n) queueMove(state, state.queue_sel, state.queue_sel + 1),
            'K' => if (state.queue_sel > 0) queueMove(state, state.queue_sel, state.queue_sel - 1),
            's' => queueShuffle(state),
            'd', 'x' => queueRemove(state, state.queue_sel),
            'h' => state.phase = state.queue_from,
            'g' => state.queue_sel = 0,
            'G' => state.queue_sel = max_idx,
            else => _ = mediaKey(arena, state, t[0]),
        },
        else => {},
    }
    return true;
}

fn drawQueue(w: *std.Io.Writer, th: theme_mod.Theme, inner: usize, rows: usize, state: *State) !void {
    const n = state.queue.len;
    if (n == 0) {
        try drawRow(w, th, inner, "  (queue is empty)", .{ .dim = true });
        try blankRows(w, th, inner, rows -| 1);
        return;
    }
    clampScroll(&state.queue_scroll, state.queue_sel, n, rows);
    const start = state.queue_scroll;
    const end = @min(start + rows, n);

    var idx = start;
    var buf: [512]u8 = undefined;
    while (idx < end) : (idx += 1) {
        const t = state.queue[idx];
        const mark = if (idx == state.queue_idx) "► " else "  ";
        const label = std.fmt.bufPrint(&buf, "{s}{s} — {s}", .{ mark, t.title, t.artist }) catch t.title;
        const tag = if (t.source == .youtube) " [yt]" else " [local]";
        try drawListRow(w, th, inner, label, tag, idx == state.queue_sel);
    }
    try blankRows(w, th, inner, rows - (end - start));
}

fn cloneTrack(a: std.mem.Allocator, t: api.Track) !api.Track {
    return .{
        .source = t.source,
        .video_id = try a.dupe(u8, t.video_id),
        .uri = try a.dupe(u8, t.uri),
        .browse_id = try a.dupe(u8, t.browse_id),
        .title = try a.dupe(u8, t.title),
        .artist = try a.dupe(u8, t.artist),
        .album = try a.dupe(u8, t.album),
        .duration_s = t.duration_s,
        .kind = try a.dupe(u8, t.kind),
    };
}

fn playQueueCurrent(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, state: *State) !void {
    state.panel_top = null;
    if (state.queue.len == 0 or state.queue_idx >= state.queue.len) return;
    const t = state.queue[state.queue_idx];
    if (!t.isPlayable()) {
        state.status = "nothing to play there";
        return;
    }

    const p = try ensurePlayer(gpa, state);
    const ready: ?[]u8 = if (state.next) |n| if (n.matches(t)) if (n.result()) |u| try gpa.dupe(u8, u) else null else null else null;
    dropNext(state);
    p.stop();
    state.now_track = t;
    state.connecting = t.source == .youtube and ready == null;
    if (state.connecting) {
        state.status = "connecting to YouTube…";
        try draw(gpa, state);
    }

    const url = ready orelse stream.resolve(gpa, io, t) catch |err| {
        log.write("stream resolve failed: {s} source={s} target={s} title=\"{s}\"", .{
            @errorName(err),
            track_mod.sourceName(t.source),
            if (t.source == .youtube) t.video_id else t.uri,
            t.title,
        });
        state.now_track = null;
        state.connecting = false;
        if (t.source == .youtube) if (staleYtdlp(gpa, io, state)) |days| {
            setStatus(state, "yt-dlp failed: it is {d} days old, update it", .{days});
            return;
        };
        state.status = switch (t.source) {
            .youtube => "yt-dlp failed (see log)",
            .local => "cannot open that file (see log)",
            .url => "cannot open that URL (see log)",
        };
        return;
    };
    defer gpa.free(url);

    try p.loadUrl(arena, url, try t.mediaTitle(arena));
    state.connecting = false;
    state.status = "";
}

fn replaygainMode(v: []const u8) [:0]const u8 {
    if (std.mem.eql(u8, v, "track")) return "track";
    if (std.mem.eql(u8, v, "album")) return "album";
    return "no";
}

const PRELOAD_LEAD_S = 30;

fn nextIndex(state: *const State) ?usize {
    if (state.queue_idx >= state.queue.len) return null;
    if (state.repeat == .track) return state.queue_idx;
    var i = state.queue_idx + 1;
    while (i < state.queue.len) : (i += 1) if (state.queue[i].isPlayable()) return i;
    if (state.repeat != .queue) return null;
    i = 0;
    while (i <= state.queue_idx) : (i += 1) if (state.queue[i].isPlayable()) return i;
    return null;
}

fn dropNext(state: *State) void {
    const n = state.next orelse return;
    if (state.next_queued) if (state.pl) |p| p.dropUpcoming();
    n.release();
    state.next = null;
    state.next_queued = false;
}

fn syncNext(gpa: std.mem.Allocator, io: std.Io, state: *State) void {
    if (!state.pl_opts.gapless) return;
    const p = state.pl orelse return;
    if (!p.has_track or state.now_track == null or state.connecting) return dropNext(state);
    const ni = nextIndex(state) orelse return dropNext(state);
    const want = state.queue[ni];
    if (state.next) |n| {
        if (!n.matches(want)) return dropNext(state);
        if (state.next_queued or !n.ready()) return;
        p.appendUrl(gpa, n.result() orelse return) catch return;
        state.next_queued = true;
        return;
    }
    const dur = p.duration() orelse return;
    const pos = p.timePos() orelse return;
    if (dur - pos > PRELOAD_LEAD_S) return;
    state.next = stream.Prefetch.start(gpa, io, want) catch null;
}

const RADIO_MAX = 25;

fn autoRadio(gpa: std.mem.Allocator, io: std.Io, state: *State) void {
    if (!state.autoplay or state.repeat != .off or state.connecting) return;
    const t = state.now_track orelse return;
    if (t.source != .youtube or t.video_id.len == 0 or t.video_id.len > state.radio_seed.len) return;
    if (nextIndex(state) != null) return;
    if (std.mem.eql(u8, state.radio_seed[0..state.radio_seed_len], t.video_id)) return;
    const n = extendRadio(gpa, io, state, t) catch |err| {
        log.write("radio failed: {s} seed={s}", .{ @errorName(err), t.video_id });
        return;
    };
    if (n > 0) setStatus(state, "autoplay · +{d} like {s}", .{ n, t.title });
}

fn extendRadio(gpa: std.mem.Allocator, io: std.Io, state: *State, seed: api.Track) !usize {
    @memcpy(state.radio_seed[0..seed.video_id.len], seed.video_id);
    state.radio_seed_len = seed.video_id.len;
    var tmp = std.heap.ArenaAllocator.init(gpa);
    defer tmp.deinit();
    const found = try api.radio(tmp.allocator(), gpa, io, seed.video_id, RADIO_MAX);
    const pa = state.play_arena.allocator();
    var grown: std.ArrayList(api.Track) = .empty;
    try grown.appendSlice(pa, state.queue);
    for (found) |t| if (!api.contains(grown.items, t)) try grown.append(pa, try cloneTrack(pa, t));
    const added = grown.items.len - state.queue.len;
    state.queue = grown.items;
    return added;
}

fn startRadio(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, state: *State) !void {
    if (state.tracks.len == 0) return;
    const t = state.tracks[state.sel_track];
    if (t.source != .youtube or t.video_id.len == 0) {
        state.status = "radio needs a YouTube song";
        return;
    }
    _ = state.play_arena.reset(.retain_capacity);
    const pa = state.play_arena.allocator();
    const q = try pa.alloc(api.Track, 1);
    q[0] = try cloneTrack(pa, t);
    state.queue = q;
    state.queue_idx = 0;
    try playQueueCurrent(gpa, arena, io, state);
    if (state.now_track == null) return;
    const n = extendRadio(gpa, io, state, q[0]) catch |err| {
        log.write("radio failed: {s} seed={s}", .{ @errorName(err), t.video_id });
        state.status = "radio failed (see log)";
        return;
    };
    setStatus(state, "radio · {d} like {s}", .{ n, q[0].title });
}

fn tookNext(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, state: *State) !void {
    const n = state.next.?;
    const ni = nextIndex(state);
    const same = if (ni) |i| n.matches(state.queue[i]) else false;
    state.next_queued = false;
    dropNext(state);
    if (!same) return queueAdvance(gpa, arena, io, state, true);
    const t = state.queue[ni.?];
    state.queue_idx = ni.?;
    state.now_track = t;
    state.status = "";
    if (state.pl) |p| try p.setTitle(arena, try t.mediaTitle(arena));
}

fn queueAdvance(gpa: std.mem.Allocator, arena: std.mem.Allocator, io: std.Io, state: *State, auto: bool) !void {
    if (state.queue.len == 0) return;
    if (auto and state.repeat == .track) {
        try playQueueCurrent(gpa, arena, io, state);
        return;
    }
    var next = state.queue_idx + 1;
    while (next < state.queue.len and !state.queue[next].isPlayable()) next += 1;
    if (next >= state.queue.len) {
        if (state.repeat == .queue) {
            var first: usize = 0;
            while (first < state.queue.len and !state.queue[first].isPlayable()) first += 1;
            if (first < state.queue.len) {
                state.queue_idx = first;
                try playQueueCurrent(gpa, arena, io, state);
                return;
            }
        }
        if (state.pl) |p| {
            p.stop();
            state.now_track = null;
            state.status = "end of queue";
        }
        return;
    }
    state.queue_idx = next;
    try playQueueCurrent(gpa, arena, io, state);
}

fn handlePlayerEvent(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    io: std.Io,
    state: *State,
    ev: player.Event,
) !void {
    switch (ev) {
        .end_file => if (state.next_queued) try tookNext(gpa, arena, io, state) else try queueAdvance(gpa, arena, io, state, true),
        .file_error => {
            const why = if (state.pl) |p| p.last_error else "";
            const t: track_mod.Track = state.now_track orelse .{ .title = "", .artist = "" };
            log.write("playback failed: {s} source={s} target={s} title=\"{s}\"", .{
                why,
                track_mod.sourceName(t.source),
                if (t.source == .youtube) t.video_id else t.uri,
                t.title,
            });
            const was_youtube = state.now_track != null and t.source == .youtube;
            state.now_track = null;
            state.connecting = false;
            if (was_youtube) if (staleYtdlp(gpa, io, state)) |days| {
                setStatus(state, "playback failed: yt-dlp is {d} days old, update it", .{days});
                return;
            };
            setStatus(state, "playback failed: {s} (see log)", .{why});
        },
        .audio_ready => term.exitOnInterrupt(RESTORE_SEQ),
        .shutdown => state.now_track = null,
        else => {},
    }
}

fn staleYtdlp(gpa: std.mem.Allocator, io: std.Io, state: *State) ?u32 {
    if (!state.ytdlp_checked) {
        state.ytdlp_checked = true;
        if (stream.ytdlpVersion(gpa, io)) |ver| {
            defer gpa.free(ver);
            state.ytdlp_age = stream.ytdlpAgeDays(ver, std.Io.Clock.real.now(io).toSeconds());
        }
    }
    const days = state.ytdlp_age orelse return null;
    return if (days >= stream.STALE_DAYS) days else null;
}

const cpWidth = text_mod.cpWidth;

const Step = struct { cols: usize, len: usize };

fn stepCols(s: []const u8, i: usize) Step {
    const b = s[i];
    if (b < 0x80) return .{ .cols = cpWidth(b), .len = 1 };
    const len: usize = switch (b) {
        0xC2...0xDF => 2,
        0xE0...0xEF => 3,
        0xF0...0xF4 => 4,
        else => return .{ .cols = 1, .len = 1 },
    };
    if (i + len > s.len) return .{ .cols = 1, .len = 1 };
    const cp = std.unicode.utf8Decode(s[i .. i + len]) catch return .{ .cols = 1, .len = 1 };
    return .{ .cols = cpWidth(cp), .len = len };
}

fn skipEscape(s: []const u8, start: usize) usize {
    var i = start + 1;
    if (i < s.len and s[i] == '[') {
        i += 1;
        while (i < s.len) : (i += 1) {
            const cc = s[i];
            if (cc >= 0x40 and cc <= 0x7e) {
                i += 1;
                break;
            }
        }
    }
    return i;
}

fn visibleCols(s: []const u8) usize {
    var cols: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b) {
            i = skipEscape(s, i);
            continue;
        }
        const st = stepCols(s, i);
        cols += st.cols;
        i += st.len;
    }
    return cols;
}

fn truncateCols(s: []const u8, max_cols: usize) []const u8 {
    if (max_cols == 0) return s[0..0];
    var cols: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b) {
            i = skipEscape(s, i);
            continue;
        }
        const st = stepCols(s, i);
        if (cols + st.cols > max_cols) return s[0..i];
        cols += st.cols;
        i += st.len;
    }
    return s;
}

fn tailCols(s: []const u8, max_cols: usize) []const u8 {
    if (visibleCols(s) <= max_cols) return s;
    var i: usize = s.len;
    var cols: usize = 0;
    while (i > 0) {
        var start = i - 1;
        while (start > 0 and (s[start] & 0xC0) == 0x80) start -= 1;
        const st = stepCols(s, start);
        if (cols + st.cols > max_cols) break;
        cols += st.cols;
        i = start;
    }
    return s[i..];
}

fn draw(gpa: std.mem.Allocator, state: *State) !void {
    const sz = term.size();
    state.np_bar_cols = 0;
    state.np_label_cols = 0;
    state.np_compact = false;
    state.np_vol_x = 0;
    state.mode_row = null;
    state.body_rows = 0;
    state.np_arc_row = null;
    state.np_next_row = null;
    state.hint = "";
    if (state.vis_view and state.now_track == null) state.vis_view = false;
    if (state.vis_view) return drawVisView(gpa, state, sz.cols, sz.rows);
    if (state.lyrics_view and state.now_track != null) return drawLyricsView(gpa, state, sz.cols, sz.rows);
    const need: usize = sz.cols * sz.rows * 32 + 4096;
    if (state.draw_buf.capacity < need) {
        try state.draw_buf.ensureTotalCapacity(gpa, need);
    }
    state.draw_buf.clearRetainingCapacity();
    var w: std.Io.Writer = .fixed(state.draw_buf.allocatedSlice());
    const width = sz.cols;
    const height = sz.rows;
    const th = state.theme;
    try w.writeAll("\x1b[?2026h\x1b[H");
    if (width < 24 or height < 6) {
        try w.print("\x1b[2J{s}{s}{s}\x1b[?2026l", .{ th.dim, truncateCols("too small", width), th.reset });
        return term.writeAll(w.buffered());
    }

    const inner = width - 2;
    const show_search = state.phase == .typing;
    const show_mode = (show_search or state.phase == .results) and height >= 8;
    const show_section = height > 6 or state.now_track == null or (!show_search and state.phase != .picker);
    var label_buf: [256]u8 = undefined;
    const label = if (state.status.len > 0 and state.phase != .picker)
        std.fmt.bufPrint(&label_buf, " ♫ hum · {s} ", .{state.status}) catch " ♫ hum "
    else
        " ♫ hum ";
    try boxTop(&w, th, inner, label);

    var body_top: usize = 1;
    if (state.phase == .picker) {
        try drawRow(&w, th, inner, state.status, .{ .dim = true });
        body_top += 1;
    }
    if (show_search) {
        try drawSearchRow(&w, th, inner, state);
        body_top += 1;
    }
    if (show_mode) {
        state.mode_row = body_top;
        try drawModeLine(&w, th, inner, state);
        body_top += 1;
    }

    var pl_buf: [MAX_PL_ROWS]usize = undefined;
    var crumb_buf: [192]u8 = undefined;
    const pls = matchedPlaylists(state, &pl_buf);
    const section = switch (state.phase) {
        .typing => if (state.query.items.len == 0)
            (if (pls.len == 0) "history" else if (state.suggestions.len == 0) "playlists" else "playlists · history")
        else if (pls.len > 0 and state.local_hits.len > 0)
            "playlists · library · suggestions"
        else if (state.local_hits.len > 0)
            "library · suggestions"
        else if (pls.len > 0 and state.suggestions.len > 0)
            "playlists · suggestions"
        else if (pls.len > 0)
            "playlists"
        else
            "suggestions",
        .results => if (state.view_pl) |vi|
            state.playlists[vi].name
        else if (state.in_feeds)
            (if (state.feed_title.len > 0)
                std.fmt.bufPrint(&crumb_buf, "podcasts · {s}", .{state.feed_title}) catch "podcasts"
            else
                "podcasts")
        else if (state.in_library)
            libraryCrumb(state, &crumb_buf)
        else if (state.yt_crumb.len > 0)
            state.yt_crumb
        else if (state.query.items.len > 0)
            std.fmt.bufPrint(&crumb_buf, "results · {s}", .{state.query.items}) catch state.query.items
        else
            "results",
        .picker => "add to playlist",
        .queue => "queue",
    };
    var sec_buf: [192]u8 = undefined;
    const show_filter = state.filter != .all and state.phase == .queue;
    const show_scope = state.scope != .both and state.phase == .queue;
    const sec_label = if (show_filter and show_scope)
        std.fmt.bufPrint(&sec_buf, "{s} ⟨^E {s}⟩ ⟨^T {s}⟩", .{ section, state.scope.label(), state.filter.label() }) catch section
    else if (show_scope)
        std.fmt.bufPrint(&sec_buf, "{s} ⟨^E {s}⟩", .{ section, state.scope.label() }) catch section
    else if (show_filter)
        std.fmt.bufPrint(&sec_buf, "{s} ⟨^T {s}⟩", .{ section, state.filter.label() }) catch section
    else
        section;
    if (show_section) {
        const sec_shown = if (show_search and visibleCols(sec_label) > inner - 4)
            "matches"
        else
            tailCols(sec_label, inner - 4);
        try w.print("{s}├─ {s}{s}{s} ", .{ th.accent, th.bold, sec_shown, th.reset });
        try w.writeAll(th.accent);
        try w.splatBytesAll("─", inner - 3 - visibleCols(sec_shown));
        try w.print("┤{s}\r\n", .{th.reset});
        body_top += 1;
    }

    const available = height - body_top - 2;
    const footer_rows = if (state.now_track != null) footerRows(available) else 0;
    const body_rows = available - footer_rows;
    state.body_top = body_top;
    state.body_rows = body_rows;
    if (state.scanning) {
        try drawScanning(&w, th, inner, body_rows, state);
    } else switch (state.phase) {
        .typing => try drawTyping(&w, th, inner, body_rows, state, pls),
        .results => try drawResults(&w, th, inner, body_rows, state),
        .picker => try drawPicker(&w, th, inner, body_rows, state),
        .queue => try drawQueue(&w, th, inner, body_rows, state),
    }

    const compact = footer_rows == 1;
    if (!compact) try boxBottom(&w, th, inner);
    if (footer_rows > 0) {
        state.np_top = body_top + body_rows + @as(usize, @intFromBool(!compact));
        try drawNowPlaying(gpa, &w, th, inner, state, footer_rows, true);
    }
    if (compact) try boxBottom(&w, th, inner);

    try drawHint(&w, th, state, mainHint(state, pls.len), width, height);
    try w.writeAll("\x1b[J\x1b[?2026l");

    try term.writeAll(w.buffered());
}

fn footerRows(available: usize) usize {
    if (available >= 9) return 6;
    if (available >= 7) return 4;
    return if (available >= 2) 1 else 0;
}

fn mainHint(state: *const State, playlists: usize) []const u8 {
    const home = "^L library · ^F podcasts · ^Q queue · ^C quit · ^Y theme";
    const browse = " · ↑↓ pick · " ++ home;
    const nav = " · ↑↓ pick · g/G top/end";
    const media = " · ␣ pause · ^V visualizer · [/] seek · -/= vol · m mute · ^R repeat";
    const queue = "⏎ play · h back · K/J move · d remove · s shuffle";
    return switch (state.phase) {
        .typing => blk: {
            if (state.sel_row) |row| {
                if (row < playlists) break :blk "⏎ open · ^X delete" ++ browse;
                if (row < playlists + state.local_hits.len) break :blk "⏎ play" ++ browse;
                break :blk "⏎ search" ++ browse;
            }
            if (state.query.items.len > 0 and completion(state).len > 0) break :blk "tab accept · ⏎ search" ++ browse;
            if (state.query.items.len == 0) break :blk if (playlists + state.suggestions.len > 0) "↑↓ pick · " ++ home else home;
            break :blk "⏎ search" ++ browse;
        },
        .results => blk: {
            if (state.sel_track >= state.tracks.len) break :blk "h back · ^L library · ^Q queue";
            const track = state.tracks[state.sel_track];
            if (isMoreRow(track)) break :blk "⏎ load more · h back" ++ nav;
            if (!track.isPlayable()) break :blk if (state.in_library) "⏎ open · h back · ^L rescan" ++ nav else "⏎ open · h back" ++ nav;
            const playing = state.now_track != null;
            const list = "⏎ play · h back · P save · d remove · a/A queue";
            const song = "⏎ play · h back · a/A queue · P save · ^Q queue view";
            if (state.view_pl != null) break :blk if (playing) list ++ media else list ++ nav;
            if (track.source == .youtube) break :blk if (playing) song ++ media ++ " · R radio" else song ++ " · R radio" ++ nav;
            break :blk if (playing) song ++ media else song ++ nav;
        },
        .picker => "⏎ add · esc cancel · ↑↓ pick · type to name a new playlist",
        .queue => if (state.now_track == null) queue ++ nav else queue ++ media,
    };
}

fn drawVisView(gpa: std.mem.Allocator, state: *State, width: usize, height: usize) !void {
    const need: usize = width * height * 32 + 4096;
    if (state.draw_buf.capacity < need) try state.draw_buf.ensureTotalCapacity(gpa, need);
    state.draw_buf.clearRetainingCapacity();
    var w: std.Io.Writer = .fixed(state.draw_buf.allocatedSlice());
    const th = state.theme;
    try w.writeAll("\x1b[?2026h\x1b[H");

    if (width < 30 or height < 10) {
        try w.writeAll("\x1b[2J");
        const msg = if (width >= 34) "make the terminal a little bigger" else "too small";
        const top = height / 2 -| 1;
        try w.print("\x1b[{d};1H{s}{s}{s}", .{ top + 1, th.dim, truncateCols(msg, width), th.reset });
        try w.writeAll("\x1b[?2026l");
        return term.writeAll(w.buffered());
    }

    const inner = width - 2;
    const np_rows: usize = if (height >= 16) 5 else 4;
    const main_h = height - np_rows - 1;
    const panel: usize = if (width >= 96) QUEUE_PANEL_COLS else 0;
    const vis_w = width - 4 - (if (panel > 0) panel + 1 else 0);
    const vis_h = main_h - 2;

    const art = coverArt(state);
    const shown = shownVis(state, art);
    var lbl_buf: [128]u8 = undefined;
    const age = if (state.vis_label_at) |at| state.tick -% at else VIS_LABEL_TICKS;
    if (age >= VIS_LABEL_TICKS) state.vis_label_at = null;
    const fade = if (age < VIS_LABEL_TICKS * 3 / 5) "" else if (age < VIS_LABEL_TICKS * 4 / 5) th.accent else th.dim;
    const label = if (age >= VIS_LABEL_TICKS) " ♫ hum " else std.fmt.bufPrint(&lbl_buf, " ♫ hum {s}{s}· {s} {d}/{d} ", .{
        if (fade.len > 0) th.reset else "",
        fade,
        vis.name(shown, state.flipbooks),
        shown + 1,
        vis.count(state.flipbooks),
    }) catch " ♫ hum ";
    try boxTop(&w, th, inner, label);

    state.mode_row = null;
    state.vis_rect = .{ .x = 2, .y = 1, .w = vis_w, .h = vis_h };
    state.panel_rect = if (panel > 0) .{ .x = vis_w + 4, .y = 1, .w = panel, .h = vis_h } else .{};
    var cv = try state.vis_bufs.canvas(gpa, vis_w, vis_h);
    vis.render(&cv, shown, state.flipbooks, &state.vis_motion, visAudio(state), state.tick, art orelse .{});

    for (0..vis_h) |y| {
        try w.print("{s}│{s} ", .{ th.accent, th.reset });
        try emitCanvasRow(&w, th, &cv, y);
        try w.writeByte(' ');
        if (panel > 0) {
            try w.print("{s}│{s}", .{ th.dim, th.reset });
            try drawQueuePanelRow(&w, th, panel, y, state);
        }
        try w.print("{s}│{s}\r\n", .{ th.accent, th.reset });
    }

    try boxBottom(&w, th, inner);

    state.np_top = main_h;
    try drawNowPlaying(gpa, &w, th, inner, state, np_rows, false);

    const hint = if (width < 76)
        "v/V visualizer · ^V back · ␣ pause · -/= vol"
    else
        "v next · V prev · ^V/esc back · ␣ pause · -/= vol · [/] seek · m mute · ^Y theme";
    try drawHint(&w, th, state, hint, width, height);
    try w.writeAll("\x1b[J\x1b[?2026l");
    try term.writeAll(w.buffered());
}

fn drawHint(w: *std.Io.Writer, th: theme_mod.Theme, state: *State, hint: []const u8, width: usize, height: usize) !void {
    state.hint = fitHint(hint, width -| 2);
    state.hint_row = height -| 1;
    try w.print("{s} {s}{s}\x1b[K", .{ th.dim, state.hint, th.reset });
}

fn fitHint(hint: []const u8, cols: usize) []const u8 {
    if (visibleCols(hint) <= cols) return hint;
    var end: usize = 0;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, hint, at, " · ")) |sep| : (at = sep + 1) {
        if (visibleCols(hint[0..sep]) > cols) break;
        end = sep;
    }
    return if (end > 0) hint[0..end] else truncateCols(hint, cols);
}

fn hintKeyAt(hint: []const u8, col: usize) ?Key {
    var at: usize = 1;
    var segs = std.mem.splitSequence(u8, hint, " · ");
    while (segs.next()) |seg| {
        const seg_cols = visibleCols(seg);
        defer at += seg_cols + 3;
        if (col < at or col >= at + seg_cols) continue;
        const tok = seg[0 .. std.mem.indexOfScalar(u8, seg, ' ') orelse seg.len];
        if (std.mem.eql(u8, tok, "type")) return null;
        var first: ?Key = null;
        var x = at;
        var i: usize = 0;
        while (i < tok.len) {
            const word: usize = if (tok[i] == '^' and i + 1 < tok.len) 2 else if (std.mem.startsWith(u8, tok[i..], "esc") or std.mem.startsWith(u8, tok[i..], "tab")) 3 else std.unicode.utf8ByteSequenceLength(tok[i]) catch 1;
            const unit = tok[i..@min(tok.len, i + word)];
            i += unit.len;
            const unit_cols = visibleCols(unit);
            defer x += unit_cols;
            if (std.mem.eql(u8, unit, "/")) continue;
            const k = unitKey(unit);
            if (first == null) first = k;
            if (col >= x and col < x + unit_cols) return k;
        }
        return first;
    }
    return null;
}

fn unitKey(u: []const u8) Key {
    if (u.len == 2 and u[0] == '^') return if (u[1] == 'C') .ctrl_c else .{ .ctrl = u[1] & 0x1f };
    const named = [_]struct { []const u8, Key }{
        .{ "esc", .escape }, .{ "tab", .tab },
        .{ "⏎", .enter },
        .{ "␣", .{ .text = " " } },
        .{ "↑", .up },
        .{ "↓", .down },
        .{ "←", .left },
        .{ "→", .right },
    };
    for (named) |n| if (std.mem.eql(u8, u, n[0])) return n[1];
    return .{ .text = u };
}

fn syncArt(gpa: std.mem.Allocator, io: std.Io, state: *State) void {
    if (!state.vis_view or state.vis_idx != vis.COVER) return;
    const t = state.now_track orelse return;
    if (state.art_job) |j| {
        if (j.matches(t)) return;
        j.release();
        state.art_job = null;
    }
    state.art_job = art_mod.Job.start(gpa, io, t) catch null;
}

fn coverArt(state: *const State) ?vis.Art {
    const t = state.now_track orelse return null;
    const j = state.art_job orelse return .{ .note = "loading cover…" };
    if (!j.matches(t) or !j.ready()) return .{ .note = "loading cover…" };
    if (j.result()) |px| return .{ .px = px, .side = art_mod.SIZE };
    return null;
}

fn shownVis(state: *const State, art: ?vis.Art) usize {
    return if (state.vis_idx == vis.COVER and art == null) vis.COVER + 1 else state.vis_idx;
}

fn visAudio(state: *State) vis.Audio {
    if (state.vis_audio_tick == state.tick) return state.vis_meter.audio;
    state.vis_audio_tick = state.tick;
    const pl = state.pl orelse return .{};
    const idle = state.connecting or pl.isPaused() or pl.isMuted();
    const r: player.Player.Levels = if (idle) .{} else pl.levels();
    return state.vis_meter.update(idle, r.level, r.left, r.right, r.bright, r.bands);
}

fn emitCanvasRow(w: *std.Io.Writer, th: theme_mod.Theme, cv: *const vis.Canvas, y: usize) !void {
    var cur: vis.Class = .none;
    var enc: [4]u8 = undefined;
    for (0..cv.w) |x| {
        const cell = cv.at(x, y);
        if (cell.cp == vis.WIDE_TAIL) continue;
        if (cell.class != cur and cell.cp != ' ') {
            try w.writeAll(th.reset);
            try w.writeAll(switch (cell.class) {
                .none => "",
                .dim => th.dim,
                .accent => th.accent,
                .strong => th.accent_strong,
            });
            cur = cell.class;
        }
        const len = std.unicode.utf8Encode(cell.cp, &enc) catch {
            try w.writeByte(' ');
            continue;
        };
        try w.writeAll(enc[0..len]);
    }
    try w.writeAll(th.reset);
}

fn drawQueuePanelRow(w: *std.Io.Writer, th: theme_mod.Theme, cols: usize, y: usize, state: *State) !void {
    const room = cols -| 2;
    var used: usize = 0;
    try w.writeByte(' ');
    if (y == 0) {
        const t = truncateCols("up next", room);
        try w.print("{s}{s}{s}", .{ th.dim, t, th.reset });
        used = visibleCols(t);
    } else if (y >= 1) {
        const qi = panelFirst(state) + (y - 1) / 2;
        if (state.queue.len > 0 and qi < state.queue.len) {
            const t = state.queue[qi];
            const playing = qi == state.queue_idx;
            if ((y - 1) % 2 == 0) {
                const mark = if (playing) "► " else "  ";
                const title = truncateCols(t.title, room -| 2);
                try w.print("{s}{s}{s}{s}{s}{s}", .{ th.accent_strong, mark, th.reset, if (playing) th.bold else "", title, th.reset });
                used = 2 + visibleCols(title);
            } else {
                const artist = truncateCols(t.artist, room -| 2);
                try w.print("  {s}{s}{s}", .{ th.dim, artist, th.reset });
                used = 2 + visibleCols(artist);
            }
        }
    }
    try w.splatByteAll(' ', (cols -| 1) -| used);
}

fn drawScanning(w: *std.Io.Writer, th: theme_mod.Theme, inner: usize, rows: usize, state: *State) !void {
    const spin = [_][]const u8{ "▁▃▅▇", "▃▅▇▅", "▅▇▅▃", "▇▅▃▁" };
    const bars = spin[(state.scan_count / 32) % spin.len];

    var buf: [256]u8 = undefined;
    const head = std.fmt.bufPrint(&buf, "  {s}  scanning your library…", .{bars}) catch "  scanning…";

    const top = @min(rows / 3, rows -| 3);
    try blankRows(w, th, inner, top);

    try drawRow(w, th, inner, head, .{});

    var line2_buf: [256]u8 = undefined;
    const line2 = std.fmt.bufPrint(&line2_buf, "      {d} files read · reading tags, nothing is being moved", .{state.scan_count}) catch "";
    if (rows >= 3) try drawRow(w, th, inner, line2, .{ .dim = true });
    if (rows >= 2) try drawRow(w, th, inner, "      press any key to stop", .{ .dim = true });

    try blankRows(w, th, inner, rows -| (top + 3));
}

fn modeGroupCols(key: []const u8, labels: []const []const u8) usize {
    var cols = visibleCols(key) + 3;
    for (labels) |label| cols += visibleCols(label) + 2;
    return cols;
}

fn drawModeGroup(
    w: *std.Io.Writer,
    th: theme_mod.Theme,
    state: *State,
    x: usize,
    key: []const u8,
    labels: []const []const u8,
    active: usize,
    only_active: bool,
    is_scope: bool,
) !usize {
    try w.print("{s}{s}{s} ", .{ th.dim, key, th.reset });
    var at = x + visibleCols(key) + 1;
    for (labels, 0..) |label, i| {
        if (only_active and i != active) continue;
        const width = visibleCols(label) + @as(usize, if (!only_active and i == active) 2 else 0);
        if (only_active) {
            try w.print("{s}{s}{s}", .{ th.accent_strong, label, th.reset });
        } else if (i == active) {
            try w.print("{s} {s} {s}", .{ th.highlight, label, th.reset });
        } else {
            try w.print("{s}{s}{s}", .{ th.dim, label, th.reset });
        }
        if (!only_active) try w.writeAll("  ");
        if (state.mode_hit_len < MAX_MODE_HITS) {
            const choice = if (only_active) labels[(i + 1) % labels.len] else label;
            const target: @FieldType(ModeHit, "target") = if (is_scope)
                .{ .scope = Scope.byName(choice) }
            else
                .{ .filter = std.meta.stringToEnum(api.Filter, choice) orelse .all };
            state.mode_hits[state.mode_hit_len] = .{ .x = at, .w = width, .target = target };
            state.mode_hit_len += 1;
        }
        at += width;
        if (!only_active) at += 2;
    }
    return at;
}

fn drawModeLine(w: *std.Io.Writer, th: theme_mod.Theme, inner: usize, state: *State) !void {
    const scopes = [_][]const u8{ "both", "youtube", "library" };
    const scope_idx: usize = switch (state.scope) {
        .both => 0,
        .youtube => 1,
        .library => 2,
    };

    const yt_filters = [_][]const u8{ "all", "songs", "videos", "albums", "artists" };
    const lib_filters = [_][]const u8{ "all", "songs", "albums", "artists" };
    const filters: []const []const u8 = if (state.scope == .library) &lib_filters else &yt_filters;
    var filter_idx: usize = 0;
    for (filters, 0..) |label, i| {
        if (std.mem.eql(u8, label, state.filter.label())) filter_idx = i;
    }

    const full = 5 + modeGroupCols("^E", &scopes) + modeGroupCols("^T", filters);
    const only_active = full > inner;
    const lead = if (inner < 24) "" else "  ";
    const gap = if (only_active) "  " else "   ";
    try w.print("{s}│{s}{s}", .{ th.accent, th.reset, lead });
    state.mode_hit_len = 0;
    const after = try drawModeGroup(w, th, state, 1 + lead.len, "^E", &scopes, scope_idx, only_active, true);
    try w.writeAll(gap);
    const end = try drawModeGroup(w, th, state, after + gap.len, "^T", filters, filter_idx, only_active, false);
    try w.splatByteAll(' ', inner + 1 -| end);
    try w.print("{s}│{s}\r\n", .{ th.accent, th.reset });
}

const RowOpts = struct { dim: bool = false };

fn boxTop(w: *std.Io.Writer, th: theme_mod.Theme, inner: usize, label: []const u8) !void {
    const shown = truncateCols(label, inner -| 1);
    try w.print("{s}╭─{s}{s}{s}{s}", .{ th.accent, th.accent_strong, shown, th.reset, th.accent });
    try w.splatBytesAll("─", (inner + 1) -| (2 + visibleCols(shown)));
    try w.print("╮{s}\r\n", .{th.reset});
}

fn boxBottom(w: *std.Io.Writer, th: theme_mod.Theme, inner: usize) !void {
    try w.print("{s}╰", .{th.accent});
    try w.splatBytesAll("─", inner);
    try w.print("╯{s}\r\n", .{th.reset});
}

fn blankRows(w: *std.Io.Writer, th: theme_mod.Theme, inner: usize, n: usize) !void {
    for (0..n) |_| try drawRow(w, th, inner, "", .{});
}

fn drawRow(w: *std.Io.Writer, th: theme_mod.Theme, inner: usize, text: []const u8, opts: RowOpts) !void {
    const t = truncateCols(text, inner -| 2);
    try w.print("{s}│{s} ", .{ th.accent, th.reset });
    if (opts.dim) try w.writeAll(th.dim);
    try w.writeAll(t);
    if (opts.dim) try w.writeAll(th.reset);
    const used = 1 + visibleCols(t);
    try w.splatByteAll(' ', inner -| used);
    try w.print("{s}│{s}\r\n", .{ th.accent, th.reset });
}

fn completion(state: *const State) []const u8 {
    const q = state.query.items;
    for (state.suggestions) |s| {
        if (s.len > q.len and std.ascii.startsWithIgnoreCase(s, q)) return s;
    }
    return "";
}

fn drawSearchRow(w: *std.Io.Writer, th: theme_mod.Theme, inner: usize, state: *State) !void {
    try w.print("{s}│{s} {s}›{s} ", .{ th.accent, th.reset, th.accent_strong, th.reset });
    const room = inner -| 3;
    const q = state.query.items;
    const focused = state.sel_row == null;
    const match = if (focused and q.len > 0) completion(state) else "";
    var ghost: []const u8 = if (q.len == 0)
        (if (state.scope == .library) "search your library" else "search songs, artists, albums…")
    else if (match.len > 0)
        match[q.len..]
    else
        "";

    const q_show = tailCols(q, room -| @as(usize, @intFromBool(focused)));
    try w.writeAll(q_show);
    var used = visibleCols(q_show);

    if (focused and used < room) {
        var cursor: []const u8 = " ";
        if (match.len > 0) {
            const first = stepCols(ghost, 0);
            if (first.cols > 0 and first.cols <= room - used) {
                cursor = ghost[0..first.len];
                ghost = ghost[first.len..];
            }
        }
        try w.print("{s}{s}{s}", .{ th.highlight, cursor, th.reset });
        used += visibleCols(cursor);
    }

    const ghost_room = room -| used;
    const g_show = truncateCols(ghost, ghost_room);
    if (g_show.len > 0) {
        try w.print("{s}{s}{s}", .{ if (q.len == 0) th.dim else th.ghost, g_show, th.reset });
        used += visibleCols(g_show);
    }

    try w.splatByteAll(' ', room -| used);
    try w.print("{s}│{s}\r\n", .{ th.accent, th.reset });
}

fn popCodepoint(buf: *std.ArrayList(u8)) void {
    if (buf.items.len == 0) return;
    var n: usize = 1;
    while (n <= buf.items.len) : (n += 1) {
        if ((buf.items[buf.items.len - n] & 0xC0) != 0x80) break;
    }
    buf.shrinkRetainingCapacity(buf.items.len - @min(n, buf.items.len));
}

fn clampScroll(scroll: *usize, sel: usize, n: usize, rows: usize) void {
    if (rows == 0 or n == 0) {
        scroll.* = 0;
        return;
    }
    if (sel < scroll.*) scroll.* = sel;
    if (sel >= scroll.* + rows) scroll.* = sel - rows + 1;
    if (scroll.* + rows > n) {
        scroll.* = if (n > rows) n - rows else 0;
    }
}

fn drawTyping(w: *std.Io.Writer, th: theme_mod.Theme, inner: usize, rows: usize, state: *State, pls: []const usize) !void {
    const total = pls.len + state.local_hits.len + state.suggestions.len;
    if (total == 0) {
        const msg = if (state.query.items.len > 0) "  no suggestions" else "  your recent searches will appear here";
        try drawRow(w, th, inner, msg, .{ .dim = true });
        try blankRows(w, th, inner, rows -| 1);
        return;
    }
    clampScroll(&state.scroll_row, state.sel_row orelse 0, total, rows);
    const start = state.scroll_row;
    const end = @min(start + rows, total);
    var idx = start;
    while (idx < end) : (idx += 1) {
        const selected = if (state.sel_row) |sl| sl == idx else false;
        if (idx < pls.len) {
            const e = state.playlists[pls[idx]];
            var tag_buf: [24]u8 = undefined;
            const tag = std.fmt.bufPrint(&tag_buf, " [{d}]", .{e.tracks.len}) catch "";
            try drawListRow(w, th, inner, e.name, tag, selected);
        } else if (idx < pls.len + state.local_hits.len) {
            const t = state.local_hits[idx - pls.len];
            var row_buf: [512]u8 = undefined;
            const label = std.fmt.bufPrint(&row_buf, "{s} — {s}", .{ t.title, t.artist }) catch t.title;
            try drawListRow(w, th, inner, label, " [local]", selected);
        } else {
            try drawListRow(w, th, inner, state.suggestions[idx - pls.len - state.local_hits.len], "", selected);
        }
    }
    try blankRows(w, th, inner, rows - (end - start));
}

fn drawListRow(w: *std.Io.Writer, th: theme_mod.Theme, inner: usize, label: []const u8, tag: []const u8, selected: bool) !void {
    try w.print("{s}│{s} ", .{ th.accent, th.reset });
    const room = inner -| 1;
    const tag_cols = visibleCols(tag);
    const text = truncateCols(label, room -| 2 -| tag_cols);

    if (selected) try w.writeAll(th.highlight);
    try w.writeAll(if (selected) "▸ " else "  ");
    try w.writeAll(text);
    if (selected) try w.writeAll(th.reset);

    try w.splatByteAll(' ', room -| (2 + visibleCols(text) + tag_cols));
    try w.print("{s}{s}{s}", .{ th.dim, tag, th.reset });
    try w.print("{s}│{s}\r\n", .{ th.accent, th.reset });
}

fn drawPicker(w: *std.Io.Writer, th: theme_mod.Theme, inner: usize, rows: usize, state: *State) !void {
    const total = state.playlists.len + 1;
    clampScroll(&state.picker_scroll, state.picker_sel, total, rows);
    const start = state.picker_scroll;
    const end = @min(start + rows, total);
    for (start..end) |i| {
        if (i == state.playlists.len) {
            var buf: [128]u8 = undefined;
            const line = std.fmt.bufPrint(&buf, "＋ new: {s}▌", .{state.picker_name.items}) catch "＋ new playlist";
            try drawListRow(w, th, inner, line, "", i == state.picker_sel);
            continue;
        }
        const e = state.playlists[i];
        var tag_buf: [24]u8 = undefined;
        const tag = std.fmt.bufPrint(&tag_buf, " [{d}]", .{e.tracks.len}) catch "";
        try drawListRow(w, th, inner, e.name, tag, i == state.picker_sel);
    }
    try blankRows(w, th, inner, rows - (end - start));
}

fn drawResults(w: *std.Io.Writer, th: theme_mod.Theme, inner: usize, rows: usize, state: *State) !void {
    if (state.tracks.len == 0) {
        try blankRows(w, th, inner, rows);
        return;
    }
    clampScroll(&state.scroll_track, state.sel_track, state.tracks.len, rows);
    const start = state.scroll_track;
    const end = @min(start + rows, state.tracks.len);
    var idx = start;
    while (idx < end) : (idx += 1) {
        const t = state.tracks[idx];
        const selected = idx == state.sel_track;
        try w.print("{s}│{s} ", .{ th.accent, th.reset });
        const room = inner -| 1;
        const mark: []const u8 = if (selected) "▸ " else "  ";

        const head_cols: usize = 2;
        const remaining = room -| head_cols;
        const sep: []const u8 = if (t.artist.len > 0) " — " else "";
        const sep_cols = visibleCols(sep);

        var kind_buf: [16]u8 = undefined;
        const kind_tag = std.fmt.bufPrint(&kind_buf, " [{s}]", .{kindShort(t.kind)}) catch "";
        const kind_cols = visibleCols(kind_tag);

        var dur_buf: [16]u8 = undefined;
        const dur_text: []const u8 = if (t.duration_s > 0)
            fmtTime(&dur_buf, @floatFromInt(t.duration_s))
        else
            "";
        const dur_cols: usize = if (remaining > 40) 9 else 0;

        const text_room = remaining -| kind_cols -| dur_cols;
        const fit = fitTitleArtist(t.title, t.artist, text_room, sep_cols);

        if (selected) try w.writeAll(th.highlight);
        try w.writeAll(mark);
        if (!selected) try w.writeAll(th.bold);
        try w.writeAll(fit.title);
        if (!selected) try w.writeAll(th.reset);
        try w.writeAll(if (selected) th.highlight else th.dim);
        try w.writeAll(sep);
        try w.writeAll(fit.artist);
        try w.writeAll(th.reset);

        try w.splatByteAll(' ', text_room -| fit.cols);

        if (dur_cols > 0) {
            var dpad = dur_cols -| visibleCols(dur_text);
            while (dpad > 0) : (dpad -= 1) try w.writeByte(' ');
            try w.print("{s}{s}{s}", .{ th.dim, dur_text, th.reset });
        }

        try w.print("{s}{s}{s}", .{ th.dim, kind_tag, th.reset });

        try w.print("{s}│{s}\r\n", .{ th.accent, th.reset });
    }
    try blankRows(w, th, inner, rows - (end - start));
}

const TitleArtist = struct { title: []const u8, artist: []const u8, cols: usize };

fn fitTitleArtist(title: []const u8, artist: []const u8, room: usize, sep_cols: usize) TitleArtist {
    const budget = if (artist.len > 0 and room > sep_cols + 4) (room * 2) / 3 else room;
    const t = truncateCols(title, budget);
    const t_cols = visibleCols(t);
    const a = truncateCols(artist, room -| t_cols -| sep_cols);
    return .{ .title = t, .artist = a, .cols = t_cols + sep_cols + visibleCols(a) };
}

fn kindShort(k: []const u8) []const u8 {
    if (std.mem.eql(u8, k, "Song")) return "song";
    if (std.mem.eql(u8, k, "Video")) return "video";
    if (std.mem.eql(u8, k, "Album")) return "album";
    if (std.mem.eql(u8, k, "Artist")) return "artist";
    if (std.mem.eql(u8, k, "Episode")) return "ep";
    if (std.mem.eql(u8, k, "Playlist")) return "list";
    if (std.mem.eql(u8, k, "Single")) return "single";
    if (std.mem.eql(u8, k, "More")) return "more";
    if (std.mem.eql(u8, k, "Profile")) return "profile";
    if (std.mem.eql(u8, k, "Feed")) return "feed";
    return k;
}

fn drawNowPlaying(gpa: std.mem.Allocator, w: *std.Io.Writer, th: theme_mod.Theme, inner: usize, state: *State, rows: usize, with_bars: bool) !void {
    const t = state.now_track.?;
    const pl = state.pl orelse return;
    const connecting = state.connecting;
    const paused = pl.isPaused();

    const pos = pl.timePos() orelse 0;
    const dur = pl.duration() orelse 0;
    var pos_buf: [16]u8 = undefined;
    var dur_buf: [16]u8 = undefined;
    const elapsed = fmtTime(&pos_buf, pos);
    const duration = fmtTime(&dur_buf, dur);
    if (rows == 1) {
        state.np_compact = true;
        state.np_label_cols = 1;
        const mark = if (connecting) "⟳" else if (paused) "‖" else "►";
        const show_duration = inner >= 16 + elapsed.len + duration.len;
        const room = inner -| (5 + elapsed.len + if (show_duration) 3 + duration.len else 0);
        const title = truncateCols(t.title, room);
        try w.print("{s}│ {s}{s}{s} {s}{s}{s}", .{ th.accent, th.accent_strong, mark, th.reset, th.bold, title, th.reset });
        try w.splatByteAll(' ', room - visibleCols(title) + 1);
        try w.print("{s}{s}", .{ th.dim, elapsed });
        if (show_duration) try w.print(" / {s}", .{duration});
        try w.print("{s} {s}│{s}\r\n", .{ th.reset, th.accent, th.reset });
        return;
    }

    const state_txt = if (connecting) "⟳ connecting…" else if (paused) "‖ paused" else "► playing";
    const rep = switch (state.repeat) {
        .off => "",
        .track => " ↻track",
        .queue => " ↻queue",
    };
    var lbl_buf: [64]u8 = undefined;
    const label = std.fmt.bufPrint(&lbl_buf, " {s}{s} ", .{ state_txt, rep }) catch " ► ";
    state.np_label_cols = visibleCols(label);
    try boxTop(w, th, inner, label);

    {
        try w.print("{s}│{s} ", .{ th.accent, th.reset });
        const room = inner -| 1;
        const sep = if (t.artist.len > 0) " — " else "";
        const fit = fitTitleArtist(t.title, t.artist, room, visibleCols(sep));
        try w.print("{s}{s}{s}", .{ th.bold, fit.title, th.reset });
        try w.print("{s}{s}{s}{s}", .{ th.dim, sep, fit.artist, th.reset });
        try w.splatByteAll(' ', room -| fit.cols);
        try w.print("{s}│{s}\r\n", .{ th.accent, th.reset });
    }

    {
        try w.print("{s}│{s} ", .{ th.accent, th.reset });
        const room = inner -| 1;
        const frac: f64 = if (dur > 0) std.math.clamp(pos / dur, 0, 1) else 0;

        var time_buf: [128]u8 = undefined;
        const muted = pl.isMuted();
        const vol: u32 = @intFromFloat(pl.volume());
        const filled_vol: u32 = if (muted) 0 else vol / 10;
        var vol_buf: [64]u8 = undefined;
        var vw: std.Io.Writer = .fixed(&vol_buf);
        var vbi: u32 = 0;
        while (vbi < 10) : (vbi += 1) {
            try vw.writeAll(if (vbi < filled_vol) "▮" else "▯");
        }
        const show_volume = room >= elapsed.len + duration.len + 30;
        const time_str = if (!show_volume)
            (if (room >= elapsed.len + duration.len + 9)
                std.fmt.bufPrint(&time_buf, "  {s} / {s}", .{ elapsed, duration }) catch ""
            else
                std.fmt.bufPrint(&time_buf, "  {s}", .{elapsed}) catch "")
        else if (muted)
            std.fmt.bufPrint(&time_buf, "  {s} / {s}  vol {s} mute", .{ elapsed, duration, vw.buffered() }) catch ""
        else
            std.fmt.bufPrint(&time_buf, "  {s} / {s}  vol {s} {d:>3}", .{ elapsed, duration, vw.buffered(), vol }) catch "";
        const bar_room = room -| visibleCols(time_str);
        state.np_bar_cols = bar_room;
        if (std.mem.indexOf(u8, time_str, "vol ")) |vol_at| state.np_vol_x = 2 + bar_room + vol_at + 4;
        const filled: usize = @intFromFloat(@as(f64, @floatFromInt(bar_room)) * frac);
        var k: usize = 0;
        try w.writeAll(th.accent_strong);
        while (k < filled) : (k += 1) try w.writeAll("▰");
        try w.writeAll(th.dim);
        while (k < bar_room) : (k += 1) try w.writeAll("▱");
        try w.writeAll(th.reset);
        try w.print("{s}{s}{s}", .{ th.dim, time_str, th.reset });
        try w.print("{s}│{s}\r\n", .{ th.accent, th.reset });
    }

    const show_bars = with_bars and rows >= 6;
    const show_next = if (with_bars) rows >= 6 else rows >= 5;

    if (show_bars) {
        state.np_arc_row = state.np_top + 3;
        try w.print("{s}│{s} ", .{ th.accent, th.reset });
        const arc_cols = @min(inner -| 1, STRIP_COLS);
        var cv = try state.vis_bufs.canvas(gpa, arc_cols, 1);
        vis.strip(&cv, &state.vis_motion, visAudio(state), if (pl.isPaused()) state.vis_motion.last_tick else state.tick);
        try emitCanvasRow(w, th, &cv, 0);
        try w.splatByteAll(' ', inner -| 1 -| arc_cols);
        try w.print("{s}│{s}\r\n", .{ th.accent, th.reset });
    }

    if (show_next) {
        state.np_next_row = state.np_top + @as(usize, if (show_bars) 4 else 3);
        try w.print("{s}│{s} ", .{ th.accent, th.reset });
        const room = inner -| 1;
        const prefix = "next ▸ ";
        const prefix_cols = visibleCols(prefix);
        try w.print("{s}{s}{s}", .{ th.dim, prefix, th.reset });

        var used_n = prefix_cols;
        const text_room = room -| used_n;
        if (nextIndex(state)) |ni| {
            const nt = state.queue[ni];
            const sep = if (nt.artist.len > 0) " — " else "";
            const fit = fitTitleArtist(nt.title, nt.artist, text_room, visibleCols(sep));
            try w.writeAll(fit.title);
            try w.print("{s}{s}{s}{s}", .{ th.dim, sep, fit.artist, th.reset });
            used_n += fit.cols;
        } else {
            const msg = "end of queue";
            const shown = truncateCols(msg, text_room);
            try w.print("{s}{s}{s}", .{ th.dim, shown, th.reset });
            used_n += visibleCols(shown);
        }
        try w.splatByteAll(' ', room -| used_n);
        try w.print("{s}│{s}\r\n", .{ th.accent, th.reset });
    }

    try boxBottom(w, th, inner);
}

fn fmtTime(buf: []u8, secs: f64) []const u8 {
    const total: u32 = @intFromFloat(@max(0, secs));
    const h = total / 3600;
    const m = (total % 3600) / 60;
    const s = total % 60;
    if (h > 0) return std.fmt.bufPrint(buf, "{d}:{d:0>2}:{d:0>2}", .{ h, m, s }) catch "0:00:00";
    return std.fmt.bufPrint(buf, "{d:0>2}:{d:0>2}", .{ m, s }) catch "00:00";
}

const testing = std.testing;

test "visibleCols counts glyphs, skipping ANSI escapes and UTF-8 continuation" {
    try testing.expectEqual(@as(usize, 3), visibleCols("abc"));
    try testing.expectEqual(@as(usize, 2), visibleCols("\x1b[31mab\x1b[0m"));
    try testing.expectEqual(@as(usize, 1), visibleCols("♫"));
    try testing.expectEqual(@as(usize, 4), visibleCols("a♫b♫"));
}

test "truncateCols cuts on column boundaries, not bytes" {
    try testing.expectEqualStrings("abc", truncateCols("abcdef", 3));
    try testing.expectEqualStrings("abcdef", truncateCols("abcdef", 99));
    try testing.expectEqualStrings("", truncateCols("abc", 0));
    try testing.expectEqualStrings("a♫", truncateCols("a♫b", 2));
}

test "visibleCols counts CJK and fullwidth as two columns" {
    try testing.expectEqual(@as(usize, 2), visibleCols("唄"));
    try testing.expectEqual(@as(usize, 8), visibleCols("うっせぇわ"[0 .. 4 * 3]));
    try testing.expectEqual(@as(usize, 5), visibleCols("a漢字"));
    try testing.expectEqual(@as(usize, 4), visibleCols("ＡＢ"));
    try testing.expectEqual(@as(usize, 2), visibleCols("\x1b[31m唄\x1b[0m"));
    try testing.expectEqual(@as(usize, 1), visibleCols("é"));
    try testing.expectEqual(@as(usize, 1), visibleCols("e\u{301}"));
}

test "column math survives invalid UTF-8 (latin-1 from suggest endpoint)" {
    const bad = "mot\xfcrhead";
    try testing.expectEqual(@as(usize, 9), visibleCols(bad));
    try testing.expectEqualStrings("mot", truncateCols(bad, 3));
    try testing.expectEqual(@as(usize, 4), visibleCols(truncateCols(bad, 4)));
    try testing.expectEqual(@as(usize, 4), visibleCols(tailCols(bad, 4)));

    const lone_lead = "ab\xf0";
    try testing.expectEqual(@as(usize, 3), visibleCols(lone_lead));
    const stray_cont = "\x80\xbfok";
    try testing.expectEqual(@as(usize, 4), visibleCols(stray_cont));
    const truncated_wide = "\xe6\xbc";
    try testing.expectEqual(@as(usize, 2), visibleCols(truncated_wide));
}

test "truncateCols never splits a wide char" {
    try testing.expectEqualStrings("漢", truncateCols("漢字", 3));
    try testing.expectEqualStrings("漢字", truncateCols("漢字", 4));
    try testing.expectEqualStrings("", truncateCols("漢字", 1));
    try testing.expectEqualStrings("a", truncateCols("a漢", 2));
}

test "tailCols keeps the last columns on wide-char boundaries" {
    try testing.expectEqualStrings("def", tailCols("abcdef", 3));
    try testing.expectEqualStrings("abc", tailCols("abc", 9));
    try testing.expectEqualStrings("字", tailCols("漢字", 3));
    try testing.expectEqualStrings("漢字", tailCols("漢字", 4));
}

test "drawRow keeps borders aligned for CJK text" {
    var buf: [512]u8 = undefined;
    for ([_][]const u8{ "ado", "うっせぇわ", "唱 / Ado", "a漢b", "🎵 mix" }) |text| {
        var w: std.Io.Writer = .fixed(&buf);
        try drawRow(&w, theme_mod.default, 40, text, .{});
        const line = std.mem.trimEnd(u8, w.buffered(), "\r\n");
        try testing.expectEqual(@as(usize, 42), visibleCols(line));
    }
}

test "drawResults keeps every row one terminal line wide" {
    var tracks = [_]api.Track{
        .{ .title = "うっせぇわ", .artist = "Ado", .video_id = "x", .kind = "Song" },
        .{ .title = "Ado - 唱 / THE FIRST TAKE", .artist = "THE FIRST TAKE", .video_id = "y", .kind = "Video" },
        .{ .title = "私は最強", .artist = "ウタ（Ado）", .video_id = "z", .kind = "Playlist" },
    };
    var st: State = .{ .phase = .results, .tracks = &tracks, .sel_track = 1 };
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const inner: usize = 60;
    try drawResults(&w, theme_mod.default, inner, tracks.len, &st);
    var it = std.mem.tokenizeAny(u8, w.buffered(), "\r\n");
    while (it.next()) |line| try testing.expectEqual(inner + 2, visibleCols(line));
}

test "typing rows put playlists before suggestions and filter by query" {
    var lists = [_]playlist.Entry{ .{ .name = "night drive" }, .{ .name = "nova" } };
    var sugs = [_][]const u8{ "nina simone", "ado" };
    var st: State = .{ .playlists = &lists, .suggestions = &sugs };
    defer st.query.deinit(testing.allocator);
    var buf: [MAX_PL_ROWS]usize = undefined;

    try testing.expectEqual(@as(usize, 2), matchedPlaylists(&st, &buf).len);
    try testing.expect(selectedSuggestion(&st) == null);
    st.sel_row = 1;
    try testing.expect(selectedSuggestion(&st) == null);
    st.sel_row = 2;
    try testing.expectEqualStrings("nina simone", selectedSuggestion(&st).?);

    try st.query.appendSlice(testing.allocator, "no");
    const filtered = matchedPlaylists(&st, &buf);
    try testing.expectEqual(@as(usize, 1), filtered.len);
    try testing.expectEqualStrings("nova", st.playlists[filtered[0]].name);
    st.sel_row = 1;
    try testing.expectEqualStrings("nina simone", selectedSuggestion(&st).?);
}

test "search hints follow focus and match the action on enter" {
    var songs = [_]api.Track{.{ .title = "唱", .artist = "Ado", .source = .local, .uri = "song.mp3" }};
    var suggestions = [_][]const u8{"ado 唱"};
    var st: State = .{ .local_hits = &songs, .suggestions = &suggestions };
    defer st.query.deinit(testing.allocator);
    try st.query.appendSlice(testing.allocator, "ado ");
    try testing.expectEqualStrings("ado 唱", completion(&st));
    try testing.expect(std.mem.startsWith(u8, mainHint(&st, 1), "tab accept"));
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try drawSearchRow(&w, theme_mod.default, 22, &st);
    try testing.expectEqual(@as(usize, 24), visibleCols(std.mem.trimEnd(u8, w.buffered(), "\r\n")));
    for ([_][]const u8{ "⏎ open", "⏎ play", "⏎ search" }, 0..) |action, row| {
        st.sel_row = row;
        try testing.expect(std.mem.startsWith(u8, mainHint(&st, 1), action));
    }
    st.phase = .results;
    st.tracks = &songs;
    try testing.expect(std.mem.startsWith(u8, mainHint(&st, 0), "⏎ play"));
    songs[0] = .{ .title = "next", .artist = "", .kind = "More" };
    try testing.expect(std.mem.startsWith(u8, mainHint(&st, 0), "⏎ load more"));
    songs[0].browse_id = "album";
    try testing.expect(std.mem.startsWith(u8, mainHint(&st, 0), "⏎ open"));
}

test "mode controls fit narrow terminals and stay clickable" {
    var st: State = .{ .scope = .youtube, .filter = .artists };
    var buf: [1024]u8 = undefined;
    for (24..110) |width| {
        var w: std.Io.Writer = .fixed(&buf);
        try drawModeLine(&w, theme_mod.default, width - 2, &st);
        const line = std.mem.trimEnd(u8, w.buffered(), "\r\n");
        try testing.expectEqual(width, visibleCols(line));
        if (width == 24) {
            try testing.expectEqual(@as(usize, 2), st.mode_hit_len);
            try testing.expect(st.mode_hits[0].target.scope == .library);
            try testing.expect(st.mode_hits[1].target.filter == .all);
        }
        if (width == 80) try testing.expectEqual(@as(usize, 8), st.mode_hit_len);
        for (st.mode_hits[0..st.mode_hit_len]) |hit| {
            try testing.expect(hit.x + hit.w < width);
        }
    }
}

test "short windows keep a track row and one visible selection" {
    for (2..32) |available| {
        const rows = footerRows(available);
        try testing.expect(rows > 0 and rows < available);
    }
    try testing.expectEqual(@as(usize, 1), footerRows(6));
    try testing.expectEqual(@as(usize, 4), footerRows(7));
    try testing.expectEqual(@as(usize, 6), footerRows(9));
}

test "playlist and picker rows stay inside the frame" {
    var tracks = [_]api.Track{
        .{ .video_id = "a", .title = "うっせぇわ", .artist = "Ado", .kind = "Song" },
    };
    var lists = [_]playlist.Entry{
        .{ .name = "night drive", .tracks = &tracks },
        .{ .name = "深夜のドライブ", .tracks = &tracks },
    };
    var st: State = .{ .playlists = &lists, .sel_row = 1, .picker_track = tracks[0] };
    st.suggestions = @constCast(&[_][]const u8{ "ado", "hong ting" });
    const inner: usize = 44;
    var buf: [8192]u8 = undefined;

    var w: std.Io.Writer = .fixed(&buf);
    try drawTyping(&w, theme_mod.default, inner, 5, &st, &[_]usize{ 0, 1 });
    var it = std.mem.tokenizeAny(u8, w.buffered(), "\r\n");
    var rows: usize = 0;
    while (it.next()) |line| : (rows += 1) try testing.expectEqual(inner + 2, visibleCols(line));
    try testing.expectEqual(@as(usize, 5), rows);

    var w2: std.Io.Writer = .fixed(&buf);
    try drawPicker(&w2, theme_mod.default, inner, 6, &st);
    var it2 = std.mem.tokenizeAny(u8, w2.buffered(), "\r\n");
    rows = 0;
    while (it2.next()) |line| : (rows += 1) try testing.expectEqual(inner + 2, visibleCols(line));
    try testing.expectEqual(@as(usize, 6), rows);
}

test "picker follows selection through wrap, resize, mouse and typing" {
    var lists = [_]playlist.Entry{ .{ .name = "first" }, .{ .name = "second" }, .{ .name = "last" } };
    var st: State = .{ .playlists = &lists, .body_top = 3, .body_rows = 2 };
    defer st.picker_name.deinit(testing.allocator);
    openPicker(&st, .{ .title = "Demo", .artist = "Artist", .video_id = "x" });
    var buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    _ = try handlePicker(testing.allocator, &st, .up);
    try drawPicker(&w, theme_mod.default, 38, st.body_rows, &st);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "▸ ＋ new:") != null);

    _ = try handleMouse(testing.allocator, testing.allocator, testing.io, &st, .{ .button = 0, .x = 4, .y = 4, .press = true });
    try testing.expectEqual(@as(usize, 2), st.picker_sel);
    w.end = 0;
    try drawPicker(&w, theme_mod.default, 38, 1, &st);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "▸ last") != null);
    _ = try handlePicker(testing.allocator, &st, .{ .text = "mix" });
    w.end = 0;
    try drawPicker(&w, theme_mod.default, 38, 1, &st);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "▸ ＋ new: mix") != null);
    _ = try handlePicker(testing.allocator, &st, .down);
    w.end = 0;
    try drawPicker(&w, theme_mod.default, 38, 2, &st);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "▸ first") != null);
}

test "fmtTime formats mm:ss and clamps negatives" {
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("00:05", fmtTime(&buf, 5));
    try testing.expectEqualStrings("01:05", fmtTime(&buf, 65));
    try testing.expectEqualStrings("10:00", fmtTime(&buf, 600));
    try testing.expectEqualStrings("00:00", fmtTime(&buf, -3));
    try testing.expectEqualStrings("1:15:00", fmtTime(&buf, 4500));
    try testing.expectEqualStrings("1:00:05", fmtTime(&buf, 3605));
}

test "clampScroll keeps selection within the viewport" {
    var s: usize = 0;
    clampScroll(&s, 12, 50, 10);
    try testing.expectEqual(@as(usize, 3), s);
    clampScroll(&s, 1, 50, 10);
    try testing.expectEqual(@as(usize, 1), s);
    var z: usize = 5;
    clampScroll(&z, 0, 0, 10);
    try testing.expectEqual(@as(usize, 0), z);
}

test "kindShort maps known kinds and passes through unknown" {
    try testing.expectEqualStrings("song", kindShort("Song"));
    try testing.expectEqualStrings("ep", kindShort("Episode"));
    try testing.expectEqualStrings("Mixtape", kindShort("Mixtape"));
}

test "gapless preloads the track queueAdvance would pick" {
    var q = [_]api.Track{
        .{ .video_id = "a", .title = "", .artist = "" },
        .{ .title = "header", .artist = "" },
        .{ .video_id = "c", .title = "", .artist = "" },
    };
    var state: State = .{ .queue = &q, .queue_idx = 0 };
    try testing.expectEqual(@as(?usize, 2), nextIndex(&state));
    state.queue_idx = 2;
    try testing.expectEqual(@as(?usize, null), nextIndex(&state));
    state.repeat = .queue;
    try testing.expectEqual(@as(?usize, 0), nextIndex(&state));
    state.repeat = .track;
    try testing.expectEqual(@as(?usize, 2), nextIndex(&state));
    state.queue = &.{};
    try testing.expectEqual(@as(?usize, null), nextIndex(&state));
}

test "replaygain config maps onto mpv values" {
    try testing.expectEqualStrings("track", replaygainMode("track"));
    try testing.expectEqualStrings("album", replaygainMode("album"));
    try testing.expectEqualStrings("no", replaygainMode("off"));
    try testing.expectEqualStrings("no", replaygainMode("loud"));
}

test "a hint that does not fit drops whole keys" {
    const h = "⏎ play · a queue · ^V visualizer";
    try testing.expectEqualStrings(h, fitHint(h, 40));
    try testing.expectEqualStrings("⏎ play · a queue", fitHint(h, 25));
    try testing.expectEqualStrings("⏎ pl", fitHint(h, 4));
}

test "clicking a hint presses the key under the cursor" {
    const hint = "v next · V prev · ^V/esc back · ␣ pause · -/= vol";
    try testing.expectEqualStrings("v", hintKeyAt(hint, 1).?.text);
    try testing.expectEqualStrings("v", hintKeyAt(hint, 5).?.text);
    try testing.expectEqualStrings("V", hintKeyAt(hint, 10).?.text);
    try testing.expectEqual(@as(u8, 0x16), hintKeyAt(hint, 20).?.ctrl);
    try testing.expect(hintKeyAt(hint, 22).? == .escape);
    try testing.expectEqual(@as(u8, 0x16), hintKeyAt(hint, 26).?.ctrl);
    try testing.expectEqualStrings(" ", hintKeyAt(hint, 33).?.text);
    try testing.expectEqualStrings("-", hintKeyAt(hint, 43).?.text);
    try testing.expectEqualStrings("=", hintKeyAt(hint, 45).?.text);
    try testing.expect(hintKeyAt(hint, 8) == null);
    try testing.expect(hintKeyAt(hint, 200) == null);
    try testing.expect(hintKeyAt("⏎ search · ^C quit", 12).? == .ctrl_c);
}
