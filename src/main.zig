//! teleportty: a terminal workspace whose panes are foot windows attached to
//! zmx sessions. This process is a small nested Wayland compositor: on the
//! desktop it is one ordinary window, inside it tiles foot (one `foot --server`,
//! one footclient per pane) into tabs and splits and draws the tab bar itself.

const std = @import("std");
const posix = std.posix;

const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const xkb = @import("xkbcommon");

const text = @import("text.zig");
const pixman = @import("pixman");
const Ime = @import("ime.zig").Ime;
const Clip = @import("clip.zig").Clip;
const hostscale = @import("hostscale.zig");
const syncmod = @import("sync.zig");
const relay = @import("relay.zig");
const update = @import("update.zig");
const palette_ui = @import("palette.zig");
const tty = @import("tty.zig");
const config = @import("config.zig");

/// Settings, read once at start.
var cfg: config.Config = .{};
const Rgb = text.Rgb;

const gpa = std.heap.c_allocator;
const log = std.log.scoped(.teleportty);

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;
extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn xkb_keysym_get_name(keysym: u32, buffer: [*]u8, size: usize) c_int;
extern "c" fn popen(command: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
extern "c" fn pclose(stream: *anyopaque) c_int;
extern "c" fn fgets(buf: [*]u8, size: c_int, stream: *anyopaque) ?[*]u8;

/// This machine's name: a pane whose host is this runs zmx directly.
var hostname: []const u8 = "local";

fn readHostname() void {
    var buf: [256]u8 = undefined;
    if (std.c.gethostname(&buf, buf.len) != 0) return;
    const name = std.mem.sliceTo(&buf, 0);
    if (name.len == 0) return;
    hostname = gpa.dupe(u8, name) catch return;
}

/// The id of the window to open last after a restart (see restartNow).
var open_last_buf: [65]u8 = undefined;
var open_last_len: usize = 0;

fn getenv(name: [*:0]const u8) ?[]const u8 {
    const v = std.c.getenv(name) orelse return null;
    return std.mem.span(v);
}

// ---------------------------------------------------------------- look

const btn_middle = 0x112;
const btn_left = 0x110;
const bar_height = 28;
/// How far apart the windows stand in the space they share: more than any
/// window is wide, and than its ground (16384).
const window_spacing = 32768;
/// The button at the right end of the tab bar (opens the palette).
const version = "0.1.18" ++ (if (@import("build_options").release) "" else if (@import("build_options").dev > 0) std.fmt.comptimePrint("-dev.{d}", .{@import("build_options").dev}) else "-dev");
const bar_button = 34;
/// The "+" after the last tab, and the "x" at the right end of a tab.
const bar_plus = 30;
const tab_close = 24;
/// (a tab narrower than this has no "x": its name needs the room)
const tab_close_min = 72;

/// How wide each of N tabs is in a window that wide (N > 0).
fn tabWidth(width: i32, n: i32) i32 {
    return @max(1, @min(tab_max_width, @divTrunc(width - bar_button - bar_plus, n)));
}
const tab_max_width = 240;
const gap = 1;

/// Colours of the chrome, all derived from the theme's background and
/// foreground (and its accent), so the tab bar follows the terminal.
const Look = struct {
    bar: Rgb = Rgb.hex(0x1a1b1e),
    tab_active: Rgb = Rgb.hex(0x2c2e33),
    fg: Rgb = Rgb.hex(0xe4e5e7),
    fg_dim: Rgb = Rgb.hex(0x8b8d93),
    divider: Rgb = Rgb.hex(0x3a3c42),
    accent: Rgb = Rgb.hex(0x6ea8fe),
    /// The colour of one-time windows, and their tab bar and its active
    /// tab: the usual ones with that colour mixed in.
    once: Rgb = Rgb.hex(0xb48ead),
    bar_once: Rgb = Rgb.hex(0x45384a),
    tab_once: Rgb = Rgb.hex(0x3c3442),
    /// The dim text on that bar (as far from its ground as the usual is
    /// from the usual bar).
    dim_once: Rgb = Rgb.hex(0x9d95a3),
    /// The mark on a tab whose terminal rang its bell.
    bell: Rgb = Rgb.hex(0xe5c07b),
    /// A program that failed.
    failed: Rgb = Rgb.hex(0xe06c75),
    /// A program that is done.
    done: Rgb = Rgb.hex(0x98c379),
    /// The box under a tab that tells what its program calls for, and its edge.
    callout: Rgb = Rgb.hex(0x24262b),
    callout_edge: Rgb = Rgb.hex(0x3f424a),
    /// Behind each terminal, for the moment it has not yet drawn at a new size.
    bg: Rgb = Rgb.hex(0x16171a),
    /// Laid over panes that are not the active one: fades them to the background.
    dim: [4]f32 = .{ 0, 0, 0, 0.28 },
};
var look: Look = .{};

fn mix(a: Rgb, b: Rgb, t: f32) Rgb {
    const f = struct {
        fn f(x: u8, y: u8, k: f32) u8 {
            return @intFromFloat(@round(@as(f32, @floatFromInt(x)) + (@as(f32, @floatFromInt(y)) - @as(f32, @floatFromInt(x))) * k));
        }
    }.f;
    return .{ .r = f(a.r, b.r, t), .g = f(a.g, b.g, t), .b = f(a.b, b.b, t) };
}

fn applyTheme() void {
    const th = cfg.theme;
    const bg = th.background orelse Rgb.hex(0x16171a);
    const fg = th.foreground orelse Rgb.hex(0xe4e5e7);
    // (magenta: the one colour of a theme the bar uses for nothing else)
    const once = th.once orelse th.palette[5] orelse th.palette[13] orelse Rgb.hex(0xb48ead);
    const tab_active = if (th.background != null) bg else mix(bg, fg, 0.10);
    look = .{
        .once = once,
        .bar_once = mix(mix(bg, Rgb.hex(0x000000), 0.22), once, 0.30),
        .tab_once = mix(tab_active, once, 0.13),
        .dim_once = mix(mix(mix(bg, Rgb.hex(0x000000), 0.22), once, 0.30), fg, 0.62),
        .bar = mix(bg, Rgb.hex(0x000000), 0.22),
        .tab_active = tab_active,
        .fg = fg,
        .fg_dim = mix(bg, fg, 0.55),
        .divider = mix(bg, fg, 0.18),
        .bg = bg,
        .bell = th.palette[11] orelse th.palette[3] orelse Rgb.hex(0xe5c07b),
        .failed = th.palette[9] orelse th.palette[1] orelse Rgb.hex(0xe06c75),
        .done = th.palette[10] orelse th.palette[2] orelse Rgb.hex(0x98c379),
        .callout = mix(bg, fg, 0.09),
        .callout_edge = mix(bg, fg, 0.32),
        .accent = th.accent orelse th.palette[12] orelse th.palette[4] orelse Rgb.hex(0x6ea8fe),
        .dim = bg.floats(1.0 - cfg.inactive_opacity),
    };
}

// ---------------------------------------------------------------- entry

pub fn main(init: std.process.Init) anyerror!void {
    const argv = init.minimal.args.vector;
    // Zig's own runtime reads the environment block the process was started
    // with, entry by entry, the first time something is logged. libc changes
    // that very block in place (an unsetenv moves the entries up and leaves a
    // hole at the end) for as long as it has not had to make it longer. So
    // make it longer once, before anything else: from here on libc works on
    // its own copy and the original stays whole.
    // (a name nothing has set: only adding a name makes libc copy)
    var own_buf: [64]u8 = undefined;
    if (std.fmt.bufPrintSentinel(&own_buf, "TELEPORTTY_OWN_ENVIRONMENT_{d}", .{std.c.getpid()}, 0)) |own| {
        _ = setenv(own.ptr, "1", 1);
        _ = unsetenv(own.ptr);
    } else |_| {}
    // Started from a shell that was itself started inside a teleportty that
    // is gone: its display is gone too, the desktop's is still known.
    if (getenv("WAYLAND_DISPLAY")) |name| if (getenv("TELEPORTTY_HOST_DISPLAY")) |outer| {
        if (!displayExists(name) and displayExists(outer)) {
            const z = gpa.dupeSentinel(u8, outer, 0) catch unreachable;
            _ = setenv("WAYLAND_DISPLAY", z, 1);
        }
    };
    if (argv.len >= 2 and std.mem.eql(u8, std.mem.span(argv[1]), "msg")) {
        return msgClient(argv[2..]);
    }
    // The relay side of sharing: a child of a running teleportty, nothing
    // of the compositor runs in it.
    if (argv.len == 3 and std.mem.eql(u8, std.mem.span(argv[1]), "sync")) relay.main(argv[2]);
    if ((argv.len == 3 or argv.len == 4) and std.mem.eql(u8, std.mem.span(argv[1]), "update")) update.main(std.mem.span(argv[2]), if (argv.len == 4) std.mem.span(argv[3]) else "", version);
    // The palette, in the terminal the running teleportty-wl has opened for it.
    // A pane's program, started by foot: see tty.zig.
    if (argv.len >= 4 and std.mem.eql(u8, std.mem.span(argv[1]), "pane")) {
        tty.paneMain(if (std.c.getenv("TELEPORTTY_SOCK")) |z| std.mem.span(z) else ipcPath(), std.mem.span(argv[2]), @ptrCast(argv.ptr + 3));
    }
    if (argv.len >= 2 and std.mem.eql(u8, std.mem.span(argv[1]), "palette")) {
        palette_ui.main(getenv("TELEPORTTY_SOCK") orelse ipcPath(), if (argv.len > 2) std.mem.span(argv[2]) else "");
    }
    if (argv.len == 2 and std.mem.eql(u8, std.mem.span(argv[1]), "--version")) {
        std.debug.print("teleportty-wl {s}\n", .{version});
        return;
    }
    if (argv.len == 2 and std.mem.eql(u8, std.mem.span(argv[1]), "--list-themes")) return config.listThemes();
    if (argv.len == 2 and std.mem.eql(u8, std.mem.span(argv[1]), "--list")) return workspaces.list();
    if (argv.len == 2 and (std.mem.eql(u8, std.mem.span(argv[1]), "--help") or std.mem.eql(u8, std.mem.span(argv[1]), "-h"))) {
        std.debug.print(
            \\teleportty-wl                 the workspace used last: the list of its windows
            \\teleportty-wl --window NAME   open that window, without the list
            \\teleportty-wl --once          a one-time window: a terminal with no session behind it
            \\teleportty-wl --new           start a new workspace
            \\teleportty-wl --share         share the workspace; prints its UUID
            \\teleportty-wl --open UUID     open a shared workspace by its UUID
            \\teleportty-wl --open NAME     open a workspace of this machine (as --list names it)
            \\teleportty-wl --list          the workspaces on this machine and their windows
            \\teleportty-wl msg COMMAND     tell the running teleportty-wl (see docs/control.md)
            \\teleportty-wl --list-themes   the colour themes `[theme] name` can take
            \\teleportty-wl --version
            \\
        , .{});
        return;
    }
    {
        var exe: [512]u8 = undefined;
        const n = std.c.readlink("/proc/self/exe", &exe, exe.len);
        if (n > 0) {
            var path: []const u8 = exe[0..@intCast(n)];
            if (std.mem.endsWith(u8, path, " (deleted)")) path = path[0 .. path.len - 10];
            self_exe = gpa.dupeSentinel(u8, path, 0) catch self_exe;
        }
    }

    // Which workspace: `--open` names one (a UUID, or one that is on this
    // machine by its name), `--new` makes one; else the one used last. Each
    // is an instance of its own (its own state and control socket), so that
    // two never mix.
    var join: ?[]const u8 = null;
    var new_uuid: ?[36]u8 = null;
    var opt_share = false;
    var opt_window: ?[]const u8 = null;
    var opt_once = false;
    {
        var i: usize = 1;
        while (i < argv.len) : (i += 1) {
            const arg = std.mem.span(argv[i]);
            const value: ?[]const u8 = if (i + 1 < argv.len) std.mem.span(argv[i + 1]) else null;
            if (std.mem.eql(u8, arg, "--open") and value != null and join == null and new_uuid == null) {
                i += 1;
                var name_buf: [64]u8 = undefined;
                if (uuidOk(value.?)) {
                    join = value.?;
                    const inst = try std.fmt.bufPrintSentinel(&name_buf, "ws-{s}", .{value.?[0..8]}, 0);
                    _ = setenv("TELEPORTTY_INSTANCE", inst, 1);
                } else if (workspaces.find(value.?, &name_buf)) |inst| {
                    _ = setenv("TELEPORTTY_INSTANCE", inst, 1);
                } else {
                    std.debug.print("teleportty-wl: no workspace \"{s}\" on this machine (see --list); another machine's is opened by its UUID\n", .{value.?});
                    std.process.exit(1);
                }
            } else if (std.mem.eql(u8, arg, "--new") and join == null and new_uuid == null) {
                var u: [36]u8 = undefined;
                newUuid(&u);
                new_uuid = u;
                var name_buf: [16]u8 = undefined;
                const inst = try std.fmt.bufPrintSentinel(&name_buf, "ws-{s}", .{u[0..8]}, 0);
                _ = setenv("TELEPORTTY_INSTANCE", inst, 1);
            } else if (std.mem.eql(u8, arg, "--share")) {
                opt_share = true;
            } else if (std.mem.eql(u8, arg, "--once")) {
                opt_once = true;
            } else if (std.mem.eql(u8, arg, "--window") and value != null and nameOk(value.?)) {
                i += 1;
                opt_window = value.?;
            } else {
                std.debug.print("usage: teleportty-wl [--open UUID|NAME | --new] [--share] [--window NAME] [--once]   (--help for the rest)\n", .{});
                std.process.exit(2);
            }
        }
    }

    // Already running: shown there (the list of its windows, or the window
    // asked for), instead of a second copy fighting over the same state.
    {
        var line_buf: [128]u8 = undefined;
        const line: []const u8 = if (opt_once) "new-window --once" else if (opt_share) "share" else if (opt_window) |name| (std.fmt.bufPrint(&line_buf, "show-window {s}", .{name}) catch "launch") else "launch";
        if (request(ipcPath(), line)) return;
        if (!opt_once and request(oldIpcPath(), if (opt_share) "share" else "new-window")) return;
    }
    workspaces.noteCurrent();

    wlr.log.init(if (getenv("TELEPORTTY_DEBUG") != null) .debug else .err, null);
    setupSignals();
    readHostname();
    cfg = config.load();
    start_list = cfg.start_list or opt_window != null;
    if (getenv("TELEPORTTY_RESTORE") != null) {
        // Started again by itself (after an update): as it was.
        start_list = false;
        _ = unsetenv("TELEPORTTY_RESTORE");
        if (getenv("TELEPORTTY_RESTORE_LAST")) |id| if (idOk(id)) {
            @memcpy(open_last_buf[0..id.len], id);
            open_last_len = id.len;
        };
        _ = unsetenv("TELEPORTTY_RESTORE_LAST");
    }
    // [share] relays: handed to the relay child the way a test hands its own
    // (which, when given, comes first).
    if (cfg.relays.items.len > 0 and getenv("TELEPORTTY_RELAYS") == null) {
        if (std.mem.join(gpa, ",", cfg.relays.items)) |joined| {
            if (gpa.dupeSentinel(u8, joined, 0)) |z| {
                _ = setenv("TELEPORTTY_RELAYS", z.ptr, 1);
                relays_from = "config";
            } else |_| {}
        } else |_| {}
    } else if (getenv("TELEPORTTY_RELAYS")) |r| {
        if (std.mem.trim(u8, r, " ,").len > 0) relays_from = "TELEPORTTY_RELAYS";
    }
    applyTheme();
    setupBindings();
    setupOnce();

    var server: Server = undefined;
    try server.init();
    defer server.deinit();
    if (join) |uuid| {
        const ws = &server.ws;
        if (ws.has_uuid and !std.mem.eql(u8, &ws.uuid, uuid)) {
            std.debug.print("teleportty-wl: {s} holds another workspace ({s})\n", .{ server.state_path, ws.uuid });
            std.process.exit(1);
        }
        @memcpy(&ws.uuid, uuid);
        ws.has_uuid = true;
        ws.shared = true;
        // Nothing of it here yet: what the relays have comes first.
        server.adopt_first = server.to_open.items.len == 0 and server.detached.items.len == 0;
    }
    if (new_uuid) |u| {
        server.ws.uuid = u;
        server.ws.has_uuid = true;
    }
    if (opt_share) {
        const uuid = server.shareOn();
        _ = std.c.write(1, uuid.ptr, uuid.len);
        _ = std.c.write(1, "\n", 1);
    }
    if (opt_window) |name| {
        if (server.findClosed(name)) |i| {
            const record = server.detached.orderedRemove(i);
            server.to_open.append(gpa, record) catch gpa.free(record);
        } else if (server.adopt_first) {
            server.want_window = name;
        } else if (server.detached.items.len == 0) {
            server.setPendingName(name);
        } else {
            std.debug.print("teleportty-wl: no window \"{s}\" in this workspace: here is the list\n", .{name});
        }
    }
    // The list of the workspace's windows comes first, in a window that is
    // none of them yet (when there is something to list).
    // (not before a one-time window: that is all such a start asks for)
    server.list_next = !opt_once and start_list and server.to_open.items.len == 0 and (server.detached.items.len > 0 or server.adopt_first);
    server.pending_once = opt_once;
    server.list_wait = server.list_next and server.adopt_first;

    var buf: [11]u8 = undefined;
    const socket = try server.wl_server.addSocketAuto(&buf);

    // Everything started from here on is a client of this compositor.
    if (getenv("WAYLAND_DISPLAY")) |outer| {
        const z = try gpa.dupeSentinel(u8, outer, 0);
        _ = setenv("TELEPORTTY_HOST_DISPLAY", z, 1);
    }
    _ = setenv("WAYLAND_DISPLAY", socket, 1);
    // Started from a terminal that is itself a zmx session: zmx would take
    // every attach below as "the session I am already in".
    _ = unsetenv("ZMX_SESSION");

    try server.startIpc(socket);
    server.openLast();
    server.placesStart();
    server.place_back = opt_window == null;
    try server.backend.start();
    server.shareStart();
    // The backend brought one window; the saved state may have had more.
    while (server.to_open.items.len > 0) {
        const before = server.to_open.items.len;
        server.createOutput();
        if (server.to_open.items.len == before) break;
    }
    server.place_back = false;
    // (the windows that came back took the place of the one asked for)
    if (server.pending_once) server.createOutput();
    server.pending_once = false;
    if (server.current == null and server.windows.items.len > 0) server.current = server.windows.items[0];
    try server.startFoot(socket);
    attachFcitx5(socket);

    log.info("running on WAYLAND_DISPLAY={s}", .{socket});
    server.wl_server.run();
}

/// Ask a running fcitx5 to serve this display too. Without fcitx5 the call
/// fails quietly. TELEPORTTY_FCITX5=off skips it.
fn attachFcitx5(display: []const u8) void {
    if (!cfg.fcitx5) return;
    if (getenv("TELEPORTTY_FCITX5")) |v| {
        if (std.mem.eql(u8, v, "off")) return;
    }
    spawn(&.{
        "busctl",                      "--user",                "--quiet",   "call",  "org.fcitx.Fcitx5", "/controller",
        "org.fcitx.Fcitx.Controller1", "OpenWaylandConnection", "s",         display,
    });
}

/// Which workspace this is, as the name its state and its control socket
/// carry: TELEPORTTY_INSTANCE (set by --open and --new, and by tests), else
/// the one used last on this machine, else "main".
fn instanceName() []const u8 {
    if (getenv("TELEPORTTY_INSTANCE")) |v| return v;
    if (instance_len == 0) {
        const name = workspaces.current(&instance_buf) orelse blk: {
            @memcpy(instance_buf[0..4], "main");
            break :blk instance_buf[0..4];
        };
        instance_len = name.len;
    }
    return instance_buf[0..instance_len];
}
var instance_buf: [64]u8 = undefined;
var instance_len: usize = 0;

/// Whether a start shows the list of the workspace's windows first
/// (else: the windows that were open when it was left).
var start_list: bool = true;

var state_dir_buf: [512]u8 = undefined;
/// Where the workspaces of this machine are kept. MAKE: it is made if it is
/// not there (and what an earlier name of the project left comes along).
fn stateDir(make: bool) ?[:0]const u8 {
    var base_buf: [400]u8 = undefined;
    const base = if (getenv("XDG_STATE_HOME")) |d| d else std.fmt.bufPrint(&base_buf, "{s}/.local/state", .{getenv("HOME") orelse return null}) catch return null;
    const dir = std.fmt.bufPrintSentinel(&state_dir_buf, "{s}/teleportty-wl", .{base}, 0) catch return null;
    if (make) {
        var old_buf: [512]u8 = undefined;
        if (std.c.access(dir, 0) != 0) if (std.fmt.bufPrintSentinel(&old_buf, "{s}/teleportty2", .{base}, 0)) |old| {
            _ = std.c.rename(old, dir);
        } else |_| {};
        _ = std.c.mkdir(dir, 0o700);
    }
    return dir;
}

fn newUuid(out: *[36]u8) void {
    var r: [16]u8 = undefined;
    _ = std.c.getrandom(&r, r.len, 0);
    r[6] = (r[6] & 0x0f) | 0x40;
    r[8] = (r[8] & 0x3f) | 0x80;
    _ = std.fmt.bufPrint(out, "{x:0>8}-{x:0>4}-{x:0>4}-{x:0>4}-{x:0>12}", .{
        std.mem.readInt(u32, r[0..4], .big),  std.mem.readInt(u16, r[4..6], .big),
        std.mem.readInt(u16, r[6..8], .big),  std.mem.readInt(u16, r[8..10], .big),
        std.mem.readInt(u48, r[10..16], .big),
    }) catch unreachable;
}

/// A name a window can have.
fn nameOk(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |ch| {
        if (ch < 0x20 or ch == '"' or ch == '\\' or ch == 0x7f) return false;
    }
    return std.unicode.utf8ValidateSlice(name);
}

/// The workspaces of this machine: one state file each (NAME.json, where
/// NAME is "main" or "ws-" and the first eight digits of the UUID), and the
/// file `current` that names the one used last.
const workspaces = struct {
    extern fn opendir(name: [*:0]const u8) ?*anyopaque;
    extern fn readdir(dir: *anyopaque) ?*extern struct { ino: u64, off: i64, reclen: u16, type: u8, name: [256]u8 };
    extern fn closedir(dir: *anyopaque) c_int;

    fn instOk(name: []const u8) bool {
        if (name.len == 0 or name.len > 40) return false;
        for (name) |ch| {
            if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') return false;
        }
        return true;
    }

    fn readFile(path: [:0]const u8, max: usize) ?[]u8 {
        const fd = std.c.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
        if (fd < 0) return null;
        defer _ = std.c.close(fd);
        var data: std.ArrayList(u8) = .empty;
        var buf: [16384]u8 = undefined;
        while (data.items.len < max) {
            const n = std.c.read(fd, &buf, buf.len);
            if (n <= 0) break;
            data.appendSlice(gpa, buf[0..@intCast(n)]) catch break;
        }
        return data.toOwnedSlice(gpa) catch null;
    }

    /// The one used last, if its state is still there. Nothing is read when
    /// the state is somewhere of its own (TELEPORTTY_STATE: tests).
    fn current(out: *[64]u8) ?[]const u8 {
        if (getenv("TELEPORTTY_STATE") != null) return null;
        const dir = stateDir(false) orelse return null;
        var path_buf: [600]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/current", .{dir}, 0) catch return null;
        const data = readFile(path, 64) orelse return null;
        defer gpa.free(data);
        const name = std.mem.trim(u8, data, " \r\n");
        if (!instOk(name)) return null;
        const file = std.fmt.bufPrintSentinel(&path_buf, "{s}/{s}.json", .{ dir, name }, 0) catch return null;
        if (std.c.access(file, 0) != 0) return null;
        @memcpy(out[0..name.len], name);
        return out[0..name.len];
    }

    /// This start is the use of this workspace: the next plain start is too.
    fn noteCurrent() void {
        if (getenv("TELEPORTTY_STATE") != null) return;
        const name = instanceName();
        if (!std.mem.eql(u8, name, "main") and !std.mem.startsWith(u8, name, "ws-")) return;
        const dir = stateDir(true) orelse return;
        var path_buf: [600]u8 = undefined;
        var tmp_buf: [600]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/current", .{dir}, 0) catch return;
        const tmp = std.fmt.bufPrintSentinel(&tmp_buf, "{s}/current.tmp", .{dir}, 0) catch return;
        const fd = std.c.open(tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, @as(std.c.mode_t, 0o600));
        if (fd < 0) return;
        const ok = std.c.write(fd, name.ptr, name.len) == @as(isize, @intCast(name.len)) and std.c.write(fd, "\n", 1) == 1;
        _ = std.c.close(fd);
        if (ok) _ = std.c.rename(tmp, path) else _ = std.c.unlink(tmp);
    }

    const Each = struct {
        inst: []const u8,
        uuid: []const u8 = "",
        shared: bool = false,
        name: []const u8 = "",
        root: std.json.ObjectMap,
    };

    /// Call F for every workspace on this machine, "main" first.
    fn each(ctx: anytype, comptime f: fn (@TypeOf(ctx), Each) void) void {
        const dir = stateDir(false) orelse return;
        const d = opendir(dir) orelse return;
        defer _ = closedir(d);
        var names: std.ArrayList([]u8) = .empty;
        defer {
            for (names.items) |n| gpa.free(n);
            names.deinit(gpa);
        }
        while (readdir(d)) |e| {
            const file = std.mem.sliceTo(&e.name, 0);
            if (!std.mem.endsWith(u8, file, ".json")) continue;
            const stem = file[0 .. file.len - 5];
            if (!std.mem.eql(u8, stem, "main") and !std.mem.startsWith(u8, stem, "ws-")) continue;
            if (!instOk(stem)) continue;
            const copy = gpa.dupe(u8, stem) catch continue;
            names.append(gpa, copy) catch gpa.free(copy);
        }
        std.mem.sort([]u8, names.items, {}, struct {
            fn lt(_: void, a: []u8, b: []u8) bool {
                const am = std.mem.eql(u8, a, "main");
                const bm = std.mem.eql(u8, b, "main");
                if (am != bm) return am;
                return std.mem.lessThan(u8, a, b);
            }
        }.lt);
        for (names.items) |inst| {
            var path_buf: [600]u8 = undefined;
            const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/{s}.json", .{ dir, inst }, 0) catch continue;
            const data = readFile(path, 8 << 20) orelse continue;
            defer gpa.free(data);
            const parsed = std.json.parseFromSlice(std.json.Value, gpa, data, .{ .allocate = .alloc_always }) catch continue;
            defer parsed.deinit();
            if (parsed.value != .object) continue;
            var one: Each = .{ .inst = inst, .root = parsed.value.object };
            if (parsed.value.object.get("workspace")) |w| if (w == .object) {
                if (w.object.get("uuid")) |v| if (v == .string and uuidOk(v.string)) {
                    one.uuid = v.string;
                };
                if (w.object.get("shared")) |v| one.shared = v == .bool and v.bool and one.uuid.len > 0;
                if (w.object.get("name")) |v| if (v == .string) {
                    one.name = v.string;
                };
            };
            f(ctx, one);
        }
    }

    /// The instance of the workspace that WHAT names: as --list shows it
    /// (main, ws-1234abcd), by the start of its UUID, or by its name.
    fn find(what: []const u8, out: *[64]u8) ?[:0]const u8 {
        const Ctx = struct { what: []const u8, out: *[64]u8, len: usize = 0, exact: bool = false };
        var ctx: Ctx = .{ .what = what, .out = out };
        each(&ctx, struct {
            fn f(c: *Ctx, e: Each) void {
                if (c.exact) return;
                const exact = std.mem.eql(u8, e.inst, c.what) or (e.name.len > 0 and std.mem.eql(u8, e.name, c.what));
                const start = c.what.len >= 4 and e.uuid.len > 0 and std.mem.startsWith(u8, e.uuid, c.what);
                if (!exact and !(start and c.len == 0)) return;
                @memcpy(c.out[0..e.inst.len], e.inst);
                c.out[e.inst.len] = 0;
                c.len = e.inst.len;
                c.exact = exact;
            }
        }.f);
        if (ctx.len == 0) return null;
        return out[0..ctx.len :0];
    }

    /// `teleportty-wl --list`.
    fn list() void {
        var cur_buf: [64]u8 = undefined;
        const Ctx = struct { cur: []const u8, n: usize = 0 };
        var ctx: Ctx = .{ .cur = current(&cur_buf) orelse "main" };
        each(&ctx, struct {
            fn f(c: *Ctx, e: Each) void {
                c.n += 1;
                const runtime = getenv("XDG_RUNTIME_DIR") orelse "/tmp";
                var sock_buf: [300]u8 = undefined;
                const running = if (std.fmt.bufPrint(&sock_buf, "{s}/teleportty-wl-{s}.sock", .{ runtime, e.inst })) |p| displayExists(p) else |_| false;
                var out_buf: [600]u8 = undefined;
                say(std.fmt.bufPrint(&out_buf, "{s} {s}\t{s}\t{s}{s}{s}{s}\n", .{
                    if (std.mem.eql(u8, c.cur, e.inst)) "*" else " ", e.inst,
                    if (e.uuid.len > 0) e.uuid else "-",
                    if (e.shared) "shared" else "not shared",
                    if (e.name.len > 0) "\t" else "",
                    e.name,
                    if (running) "\trunning" else "",
                }) catch return);
                const ws = e.root.get("windows") orelse return;
                if (ws != .array) return;
                for (ws.array.items) |w| {
                    if (w != .object) continue;
                    const name = if (w.object.get("name")) |v| (if (v == .string) v.string else "") else "";
                    const tabs: usize = if (w.object.get("tabs")) |v| (if (v == .array) v.array.items.len else 0) else 0;
                    const open = if (w.object.get("open")) |o| (o != .bool or o.bool) else true;
                    say(std.fmt.bufPrint(&out_buf, "    {s}\t{d} tab{s}{s}\n", .{ name, tabs, if (tabs == 1) "" else "s", if (running and open) "\topen" else "" }) catch continue);
                }
            }
        }.f);
        if (ctx.n == 0) say("no workspace yet: teleportty-wl starts one\n");
    }

    fn say(text_: []const u8) void {
        _ = std.c.write(1, text_.ptr, text_.len);
    }
};

var ipc_path_buf: [300]u8 = undefined;

/// The control socket of this instance.
/// Somebody listens on the Wayland display of that name (a compositor
/// that was killed leaves its socket behind: the file alone says nothing).
fn displayExists(name: []const u8) bool {
    var addr: std.c.sockaddr.un = .{ .family = std.c.AF.UNIX, .path = undefined };
    @memset(&addr.path, 0);
    _ = (if (name.len > 0 and name[0] == '/')
        std.fmt.bufPrint(addr.path[0 .. addr.path.len - 1], "{s}", .{name})
    else
        std.fmt.bufPrint(addr.path[0 .. addr.path.len - 1], "{s}/{s}", .{ getenv("XDG_RUNTIME_DIR") orelse return false, name })) catch return false;
    const fd = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM | std.c.SOCK.CLOEXEC, 0);
    if (fd < 0) return false;
    defer _ = std.c.close(fd);
    return std.c.connect(fd, @ptrCast(&addr), @sizeOf(std.c.sockaddr.un)) == 0;
}

fn ipcPath() [:0]const u8 {
    const runtime = getenv("XDG_RUNTIME_DIR") orelse "/tmp";
    return std.fmt.bufPrintSentinel(&ipc_path_buf, "{s}/teleportty-wl-{s}.sock", .{ runtime, instanceName() }, 0) catch "/tmp/teleportty-wl.sock";
}

/// Where a copy started before the project was named teleportty-wl listens:
/// one that still runs is found there (and not started a second time).
var old_ipc_path_buf: [512]u8 = undefined;
fn oldIpcPath() [:0]const u8 {
    const runtime = getenv("XDG_RUNTIME_DIR") orelse "/tmp";
    return std.fmt.bufPrintSentinel(&old_ipc_path_buf, "{s}/teleportty2-{s}.sock", .{ runtime, instanceName() }, 0) catch "/tmp/teleportty2.sock";
}

/// Send LINE to the socket at PATH and copy the reply to stdout.
fn request(path: []const u8, line: []const u8) bool {
    const fd = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM, 0);
    if (fd < 0) return false;
    defer _ = std.c.close(fd);
    var addr: std.c.sockaddr.un = .{ .family = std.c.AF.UNIX, .path = undefined };
    if (path.len >= addr.path.len) return false;
    @memset(&addr.path, 0);
    @memcpy(addr.path[0..path.len], path);
    if (std.c.connect(fd, @ptrCast(&addr), @sizeOf(std.c.sockaddr.un)) != 0) return false;
    // Something listens there. If it does not answer, it hangs: say so and
    // stop, do not hang with it and do not start a second copy beside it.
    const tv: std.c.timeval = .{ .sec = 3, .usec = 0 };
    _ = std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.RCVTIMEO, &tv, @sizeOf(std.c.timeval));
    _ = std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.SNDTIMEO, &tv, @sizeOf(std.c.timeval));
    _ = std.c.write(fd, line.ptr, line.len);
    _ = std.c.write(fd, "\n", 1);
    var buf: [4096]u8 = undefined;
    var got = false;
    defer if (!got) {
        std.debug.print("teleportty-wl: the running teleportty-wl ({s}) does not answer\n", .{path});
        std.process.exit(1);
    };
    while (true) {
        const r = std.c.read(fd, &buf, buf.len);
        if (r <= 0) break;
        got = true;
        _ = std.c.write(1, &buf, @intCast(r));
    }
    return true;
}

fn uuidOk(s: []const u8) bool {
    if (s.len != 36) return false;
    for (s, 0..) |c, i| {
        const dash = i == 8 or i == 13 or i == 18 or i == 23;
        if (dash != (c == '-')) return false;
        if (!dash and !std.ascii.isHex(c)) return false;
    }
    return true;
}

fn nowMs() i64 {
    var ts: posix.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

fn nowUnix() u64 {
    var ts: posix.timespec = undefined;
    _ = std.c.clock_gettime(.REALTIME, &ts);
    return @intCast(@max(0, ts.sec));
}

/// A name as it may be kept and drawn: one line, no quotes to escape, not endless.
fn cleanName(buf: *[64]u8, name: []const u8) []const u8 {
    var n: usize = 0;
    var it = std.unicode.Utf8View.initUnchecked(if (std.unicode.utf8ValidateSlice(name)) name else "").iterator();
    while (it.nextCodepointSlice()) |cp| {
        if (cp.len == 1 and (cp[0] < 0x20 or cp[0] == 0x7f or cp[0] == '"' or cp[0] == '\\')) continue;
        if (n + cp.len > buf.len) break;
        @memcpy(buf[n..][0..cp.len], cp);
        n += cp.len;
    }
    return std.mem.trim(u8, buf[0..n], " ");
}

fn idOk(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    for (id) |c| if (!std.ascii.isAlphanumeric(c)) return false;
    return true;
}

const d_index = "teleportty/v2/index";
const d_window = "teleportty/v2/window/";
/// When each session was last looked at ("last viewed" below).
const d_viewed = "teleportty/v2/viewed";
/// The stamp of a deletion: nothing is newer.
const stamp_deleted: u64 = std.math.maxInt(u64);
/// How long the mark of a deleted window is remembered here (seconds).
const deleted_keep: u64 = 180 * 24 * 60 * 60;

/// What is shared about the workspace as a whole.
const Workspace = struct {
    uuid: [36]u8 = undefined,
    has_uuid: bool = false,
    shared: bool = false,
    name: []u8 = &.{},
    revision: u64 = 0,
    updated_at: u64 = 0,
    /// Other machines it has been used with, as the JSON array it came as.
    hosts: []u8 = &.{},
    /// What the index said when it was last given a revision (0: not yet).
    hash: u64 = 0,
};

const Deleted = struct { id: []u8, at: u64 };

fn setupSignals() void {
    const ign = posix.Sigaction{
        .handler = .{ .handler = posix.SIG.IGN },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    // SIGPIPE: a client may hang up mid-write. SIGCHLD: children are never
    // waited for; the pane's window going away is the signal that matters.
    posix.sigaction(posix.SIG.PIPE, &ign, null);
    posix.sigaction(posix.SIG.CHLD, &ign, null);
}

/// Start ARGV detached from this process. Never blocks.
fn spawn(argv: []const []const u8) void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const c_argv = a.allocSentinel(?[*:0]const u8, argv.len, null) catch return;
    for (argv, 0..) |s, i| c_argv[i] = (a.dupeSentinel(u8, s, 0) catch return).ptr;

    const pid = std.c.fork();
    if (pid < 0) {
        log.err("fork failed", .{});
        return;
    }
    if (pid == 0) {
        _ = std.c.setsid();
        _ = posix.system.sigprocmask(posix.SIG.SETMASK, &posix.sigemptyset(), null);
        const dfl = posix.Sigaction{
            .handler = .{ .handler = posix.SIG.DFL },
            .mask = posix.sigemptyset(),
            .flags = 0,
        };
        // An ignored signal stays ignored across exec; foot needs SIGCHLD.
        posix.sigaction(posix.SIG.PIPE, &dfl, null);
        posix.sigaction(posix.SIG.CHLD, &dfl, null);
        _ = execvp(c_argv[0].?, c_argv.ptr);
        std.c._exit(127);
    }
}

// ---------------------------------------------------------------- model

fn isLocalHost(host: []const u8) bool {
    return std.mem.eql(u8, host, hostname) or std.mem.eql(u8, host, "local") or std.mem.eql(u8, host, "localhost");
}

const Dir = enum { right, down };
const Side = enum { left, right, up, down };

const Node = struct {
    parent: ?*Node = null,
    kind: union(enum) {
        leaf: *Pane,
        split: struct { dir: Dir, ratio: f32, a: *Node, b: *Node },
    },
};

/// One slot of a tab: a zmx session on a host, shown by one foot window.
/// What the program in a pane says about itself (OSC 7501, OSC 9;4), and
/// whether the pane's connection is away. Of this machine and this run:
/// not saved, not shared.
const State = enum { none, working, blocked, done, failed, paused };
const Status = struct {
    state: State = .none,
    kind: enum { none, permission, question, auth } = .none,
    progress: ?u8 = null,
    msg: [200]u8 = undefined,
    msg_len: usize = 0,
    /// Blocked, failed or done, and the pane has not been looked at since.
    unseen: bool = false,
    /// It speaks OSC 7501: its OSC 9;4 is not read any more.
    speaks: bool = false,
    /// The connection to its machine is being made again.
    away: bool = false,
    told_at: i64 = 0,
    /// When it came to be in this state (nowMs).
    since: i64 = 0,

    fn text(st: *const Status) []const u8 {
        return st.msg[0..st.msg_len];
    }

    /// 0: nothing to go to; lower is more urgent.
    fn urgency(st: *const Status) u8 {
        return switch (st.state) {
            .blocked => 1,
            .failed => 2,
            .done => if (st.unseen) 3 else 0,
            else => 0,
        };
    }

    fn word(st: *const Status, buf: []u8) []const u8 {
        if (st.away) return "reconnecting...";
        return switch (st.state) {
            .none => "",
            .working => if (st.progress) |pr| (std.fmt.bufPrint(buf, "working {d}%", .{pr}) catch "working") else "working",
            .blocked => switch (st.kind) {
                .permission => "needs permission",
                .question => "question",
                .auth => "needs login",
                .none => "blocked",
            },
            .done => "done",
            .failed => "error",
            .paused => "paused",
        };
    }
};

const label_height = 20;

const Pane = struct {
    tab: *Tab,
    node: *Node,
    host: []const u8,
    session: []const u8,
    app_id: [:0]const u8,
    tree: *wlr.SceneTree,
    dim: *wlr.SceneRect,
    /// The lines to the neighbours (the right one and the lower one; at the
    /// window's edge they fall outside it).
    edge_r: ?*wlr.SceneRect = null,
    edge_b: ?*wlr.SceneRect = null,
    toplevel: ?*Toplevel = null,
    /// Its line of text above the terminal, in a tab with several panes.
    label_buf: *wlr.SceneBuffer,
    status: Status = .{},
    /// When its bell rang (nowMs), for as long as `bell` holds.
    bell_at: i64 = 0,
    /// What the relay knows it by (see tty.zig); never used twice.
    id: u32 = 0,
    spawned: bool = false,
    /// The session was named here and does not exist yet.
    fresh: bool = false,
    /// A terminal of a one-time window: its program runs in it directly,
    /// there is no session behind it (`session` is `~N`, a name no session
    /// can have, by which it is told from the other panes).
    once: bool = false,
    /// Rang its bell while nobody was looking; until it is focused.
    bell: bool = false,
    box: wlr.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    sent_w: i32 = 0,
    sent_h: i32 = 0,

    fn isLocal(pane: *const Pane) bool {
        return isLocalHost(pane.host);
    }

    /// What it is called where its session's name would stand: that name,
    /// or for a one-time terminal the program it was started with.
    fn shown(pane: *const Pane) []const u8 {
        if (!pane.once) return pane.session;
        return if (pane.isLocal()) once_program else "ssh";
    }

    fn label(pane: *const Pane, buf: []u8) []const u8 {
        if (pane.isLocal()) return pane.shown();
        return std.fmt.bufPrint(buf, "{s}:{s}", .{ pane.host, pane.shown() }) catch pane.shown();
    }
};

/// What a one-time terminal on this machine runs when [terminal] command
/// names nothing, and the name of what it runs (see Pane.shown).
var once_shell: []const u8 = "/bin/sh";
var once_program: []const u8 = "sh";

fn setupOnce() void {
    if (getenv("SHELL")) |sh| if (sh.len > 0 and sh[0] == '/') {
        once_shell = sh;
    };
    const first = if (cfg.command.items.len > 0) cfg.command.items[0] else once_shell;
    const base = std.fs.path.basename(first);
    if (base.len > 0 and textOk(base)) once_program = base;
}

/// The name of a one-time terminal (`~N`).
fn onceName(s: []const u8) bool {
    if (s.len < 2 or s.len > 12 or s[0] != '~') return false;
    for (s[1..]) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// What a one-time terminal on another machine runs: ssh, and nothing that
/// would outlive it. $1 host, $2 the pane's title, $3 options (k: keep-alive);
/// the words after them are what runs there instead of the login shell.
const once_remote_script =
    \\host=$1; label=$2; opts=$3; ssh=${TELEPORTTY_SSH:-ssh}
    \\shift 3; cmd=
    \\for a; do cmd="$cmd '$(printf %s "$a" | sed "s/'/'\\\\''/g")'"; done
    \\case $opts in *k*) set -- -o ServerAliveInterval=5 -o ServerAliveCountMax=2 -o ConnectTimeout=10;; *) set --;; esac
    \\printf '\033]2;%s\007' "$label"
    \\if [ -n "$cmd" ]; then
    \\  "$ssh" -t "$@" -- "$host" "PATH=\"\$HOME/.local/bin:\$HOME/bin:\$PATH\"; exec$cmd"
    \\else
    \\  "$ssh" -t "$@" -- "$host"
    \\fi
    \\st=$?
    \\[ "$st" -eq 255 ] || exit "$st"
    \\stty sane 2>/dev/null
    \\printf '\033[?1049l\033[?1000l\033[?1002l\033[?1003l\033[?1006l\033[?2004l\033[?25h\033[0m'
    \\printf '\033]2;%s (disconnected)\007' "$label"
    \\printf '\r\n\033[33m[teleportty] no connection to %s. A one-time terminal does not come back. Enter closes\033[0m\r\n' "$host"
    \\read -r _
    \\exit 0
;

/// A command line of [session], for the session NAME.
fn sessionCommand(a: std.mem.Allocator, template: []const u8, name: []const u8) ?[]const u8 {
    if (!Server.validName(name)) return null;
    return std.mem.replaceOwned(u8, a, template, "{name}", name) catch null;
}

/// What a pane on another machine runs: ssh into the session, and when the
/// connection (not the session) ends, wait and connect again. The pane stays
/// where it is meanwhile. $1 host, $2 session, $3 the pane's title.
///
/// ssh leaves with 255 for its own failures and with the remote status
/// otherwise, so a session that ended closes the pane as it does locally.
/// A bare ssh command has a minimal PATH; zmx usually lives in ~/.local/bin.
/// $6 is the command line that attaches to the session ([session] attach).
const remote_script =
    \\host=$1; sess=$2; label=$3; opts=$4; stamp=$5; attach=$6; ssh=${TELEPORTTY_SSH:-ssh}; n=0
    \\shift 6; cmd=
    \\for a; do cmd="$cmd '$(printf %s "$a" | sed "s/'/'\\\\''/g")'"; done
    \\case $opts in *k*) set -- -o ServerAliveInterval=5 -o ServerAliveCountMax=2 -o ConnectTimeout=10;; *) set --;; esac
    \\while :; do
    \\  printf '\033]2;%s\007' "$label"
    \\  [ "$n" -gt 0 ] && printf '\033]9911;back\033\\'
    \\  start=$(date +%s)
    \\  "$ssh" -t "$@" -- "$host" \
    \\    "PATH=\"\$HOME/.local/bin:\$HOME/bin:\$PATH\"; exec $attach$cmd"
    \\  st=$?
    \\  if [ "$st" -eq 127 ] || [ "$st" -eq 126 ]; then
    \\    printf '\r\n\033[33m[teleportty] could not run the session command on %s (exit code %s). Enter closes\033[0m\r\n' "$host" "$st"
    \\    read -r _
    \\  fi
    \\  [ "$st" -eq 255 ] || exit "$st"
    \\  if [ "$n" -eq 0 ] && [ $(( $(date +%s) - start )) -le 30 ]; then
    \\    printf '\r\n\033[33m[teleportty] could not reach %s. If this device reaches that machine by another name or route, say where it is with a Host %s entry in ~/.ssh/config\033[0m\r\n' "$host" "$host"
    \\  fi
    \\  [ $(( $(date +%s) - start )) -gt 30 ] && n=0
    \\  case $((n + 1)) in 1) wait=1;; 2) wait=2;; 3) wait=4;; 4) wait=8;; 5) wait=15;; *) wait=30;; esac
    \\  case $opts in *r*) ;; *) wait=0;; esac
    \\  stty sane 2>/dev/null
    \\  printf '\033[?1049l\033[?1000l\033[?1002l\033[?1003l\033[?1006l\033[?2004l\033[?25h\033[0m'
    \\  printf '\033]2;%s (disconnected)\007' "$label"
    \\  printf '\033]9911;away\033\\'
    \\  n=$((n + 1))
    \\  if [ "$wait" -gt 0 ]; then
    \\    printf '\r\n\033[33m[teleportty] lost the connection to %s. Reconnecting in %s s (Enter: now / Ctrl+C: close)\033[0m\r\n' "$host" "$wait"
    \\  else
    \\    printf '\r\n\033[33m[teleportty] lost the connection to %s (Enter: reconnect / Ctrl+C: close)\033[0m\r\n' "$host"
    \\  fi
    \\  seen=; [ -r "$stamp" ] && read -r seen < "$stamp"
    \\  left=$wait; last=$(date +%s)
    \\  while :; do
    \\    read -t 1 _ 2>/dev/null; r=$?
    \\    [ "$r" -eq 0 ] && break
    \\    [ "$r" -eq 1 ] && exit 0
    \\    [ "$r" -eq 2 ] && sleep 1
    \\    now=$(date +%s)
    \\    [ $((now - last)) -gt 5 ] && break
    \\    last=$now
    \\    cur=; [ -r "$stamp" ] && read -r cur < "$stamp"
    \\    [ "$cur" != "$seen" ] && break
    \\    if [ "$wait" -gt 0 ]; then left=$((left - 1)); [ "$left" -le 0 ] && break; fi
    \\  done
    \\done
;

/// A divider held by the mouse: the split it belongs to and the area that
/// split fills.
const Drag = struct {
    node: *Node,
    box: wlr.Box,
    window: *Window,
};

/// The palette: a terminal of its own, laid over the window it was asked
/// for in (see the "palette" section below).
const Palette = struct {
    window: *Window,
    tree: *wlr.SceneTree,
    /// over the whole window, so that the palette stands out
    shade: *wlr.SceneRect,
    frame: *wlr.SceneRect,
    /// what is seen until the terminal has drawn
    back: *wlr.SceneRect,
    toplevel: ?*Toplevel = null,
    box: wlr.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    asked_at: i64 = 0,
};

const palette_app_id = "teleportty-palette";

/// This program, for what is started as a part of it.
var self_exe: [:0]const u8 = "teleportty-wl";
/// Where the list of relays comes from (said by `msg sharing`).
var relays_from: []const u8 = "built-in";

/// How an action is written as a command (`teleportty-wl msg ...`).
fn actionText(buf: []u8, action: Action) []const u8 {
    return switch (action) {
        .new_tab => "new-tab",
        .close_tab => "close-tab",
        .next_tab => "next-tab",
        .prev_tab => "prev-tab",
        .last_tab => "last-tab",
        .zoom => "zoom",
        .new_window => "new-window",
        .new_once_window => "new-window --once",
        .close_window => "close-window",
        .window_list => "window-list",
        .palette => "palette",
        .palette_at => |at| switch (at) {
            .rename_window => "rename-window",
            .delete_window => "delete-window",
            .move_tab => "",
        },
        .move_tab_new => "move-tab new",
        .reconnect => "reconnect",
        .next_attention => "next-attention",
        .quit => "quit",
        .goto_tab => |i| std.fmt.bufPrint(buf, "goto-tab {d}", .{i + 1}) catch "",
        .split => |d| std.fmt.bufPrint(buf, "split {s}", .{@tagName(d)}) catch "",
        .focus => |d| std.fmt.bufPrint(buf, "focus {s}", .{@tagName(d)}) catch "",
    };
}

/// "Ctrl+Shift+T".
fn keyText(buf: []u8, b: Binding) []const u8 {
    var name: [64]u8 = undefined;
    const n = xkb_keysym_get_name(@intFromEnum(b.sym), &name, name.len);
    if (n <= 0) return "";
    var key = name[0..@intCast(n)];
    if (key.len == 1) key[0] = std.ascii.toUpper(key[0]);
    return std.fmt.bufPrint(buf, "{s}{s}{s}{s}{s}", .{
        if (b.mods.ctrl) "Ctrl+" else "", if (b.mods.alt) "Alt+" else "", if (b.mods.shift) "Shift+" else "",
        if (b.mods.logo) "Super+" else "", key,
    }) catch "";
}

/// What the panes of a tab call for, told in a box under the tab: by itself
/// for a while when a pane begins to call, or for as long as the pointer
/// rests on the tab. It never has the keyboard.
const Callout = struct {
    window: *Window,
    tab: *Tab,
    buf: *wlr.SceneBuffer,
    /// The pointer brought it (else it came by itself).
    hover: bool,
    /// Its tab was the one before the user when it came.
    was_before: bool,
    shown_at: i64,
    /// When it goes unless something holds it.
    until: i64,
    /// When it began to fade away (0: it is not going).
    going_at: i64 = 0,
    /// Where it is in its window, and which pane each part of it is about.
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,
    rows: [max_rows]struct { y0: i32, y1: i32, pane: u32 } = undefined,
    n_rows: usize = 0,

    const max_rows = 4;
    /// How long one that came by itself stays, how long the pointer must
    /// rest on a tab, how long a pointer that does not move holds one, and
    /// how long it takes to come and to go.
    const stay_ms = 5000;
    const rest_ms = 400;
    const hold_ms = 15000;
    const in_ms = 150;
    const out_ms = 200;
};

/// The list of closed windows, drawn over the window it was asked for in.
const Chooser = struct {
    window: *Window,
    buf: *wlr.SceneBuffer,
    sel: usize,
};

const Tab = struct {
    window: *Window,
    tree: *wlr.SceneTree,
    root: ?*Node = null,
    focus: ?*Pane = null,
    zoom: bool = false,
    /// The mark the bar shows for it, and when that one came.
    mark: Server.Mark = .none,
    mark_at: i64 = 0,
    /// How high the panes' label lines are here (0: there are none).
    label_h: i32 = 0,
    /// The name given by hand ("" for none: the tab is called after what
    /// its terminal shows).
    name_buf: [64]u8 = undefined,
    name_len: usize = 0,

    fn name(tab: *const Tab) []const u8 {
        return tab.name_buf[0..tab.name_len];
    }

    /// NEW is "" or passes textOk.
    fn setName(tab: *Tab, new: []const u8) void {
        if (new.len > tab.name_buf.len) return;
        @memcpy(tab.name_buf[0..new.len], new);
        tab.name_len = new.len;
    }

    /// The name out of a saved or shared tab, if it has a good one.
    fn nameFrom(tab: *Tab, tv: std.json.Value) void {
        if (tv != .object) return;
        const v = tv.object.get("name") orelse return;
        if (v == .string and textOk(v.string)) tab.setName(v.string);
    }

    /// What the tab is called: the name given by hand, else the title its
    /// focused terminal's program has set (behind the machine's name, for a
    /// terminal elsewhere), else the session.
    fn text(tab: *const Tab, buf: []u8) []const u8 {
        if (tab.name_len > 0) return tab.name();
        const pane = tab.focus orelse return "";
        var label_buf: [160]u8 = undefined;
        const label = pane.label(&label_buf);
        if (pane.toplevel) |t| if (t.xdg_toplevel.title) |z| {
            // foot starts with the title we gave it: only what a program set counts.
            const title = std.mem.span(z);
            if (title.len > 0 and !std.mem.eql(u8, title, label)) {
                // (ours with a note behind it, as while a connection is down)
                if (std.mem.startsWith(u8, title, label)) return std.fmt.bufPrint(buf, "{s}", .{title}) catch label_copy(buf, label);
                if (pane.isLocal()) return std.fmt.bufPrint(buf, "{s}", .{title}) catch title[0..@min(title.len, buf.len)];
                return std.fmt.bufPrint(buf, "{s}: {s}", .{ pane.host, title }) catch label_copy(buf, label);
            }
        };
        return label_copy(buf, label);
    }

    /// The same without the machine's name, for where that is shown apart
    /// (the tab bar's box).
    fn plain(tab: *const Tab, buf: []u8) []const u8 {
        if (tab.name_len > 0) return tab.name();
        const pane = tab.focus orelse return "";
        if (pane.isLocal()) return tab.text(buf);
        var label_buf: [160]u8 = undefined;
        const label = pane.label(&label_buf);
        if (pane.toplevel) |t| if (t.xdg_toplevel.title) |z| {
            const title = std.mem.span(z);
            if (title.len > 0 and !std.mem.eql(u8, title, label)) {
                // (ours with a note behind it: the session and the note)
                const rest = if (std.mem.startsWith(u8, title, label)) title[pane.host.len + 1 ..] else title;
                return label_copy(buf, rest);
            }
        };
        return label_copy(buf, pane.shown());
    }

    /// What the box of a tab on another machine says: the machine's name
    /// without the user, its first five characters.
    fn machine(tab: *const Tab) []const u8 {
        const pane = tab.focus orelse return "";
        if (pane.isLocal()) return "";
        var host: []const u8 = pane.host;
        if (std.mem.lastIndexOfScalar(u8, host, '@')) |i| host = host[i + 1 ..];
        var end: usize = 0;
        var count: usize = 0;
        while (end < host.len and count < 5) : (count += 1) {
            end += std.unicode.utf8ByteSequenceLength(host[end]) catch 1;
        }
        return host[0..@min(end, host.len)];
    }

    fn label_copy(buf: []u8, label: []const u8) []const u8 {
        const n = @min(buf.len, label.len);
        @memcpy(buf[0..n], label[0..n]);
        return buf[0..n];
    }
};

/// A name a person gives (to a window, to a tab): 1 to 64 bytes of UTF-8
/// that go into JSON as they are.
fn textOk(s: []const u8) bool {
    if (s.len == 0 or s.len > 64) return false;
    for (s) |ch| if (ch < 0x20 or ch == '"' or ch == '\\' or ch == 0x7f) return false;
    return std.unicode.utf8ValidateSlice(s);
}

/// One window on the desktop = one output of this compositor.
const Window = struct {
    server: *Server,
    wlr_output: *wlr.Output,
    tree: *wlr.SceneTree,
    bg: *wlr.SceneRect,
    bar: *wlr.SceneBuffer,
    /// The marks of the tabs, one for each, over the bar: they fade by
    /// themselves, without the bar being drawn again.
    marks: std.ArrayList(*wlr.SceneBuffer) = .empty,
    tabs: std.ArrayList(*Tab) = .empty,
    cur: usize = 0,
    x: i32 = 0,
    y: i32 = 0,
    width: i32 = 0,
    height: i32 = 0,
    /// The outer window (Wayland backend only), and its size in the desktop's units.
    host: ?*hostscale.Surface = null,
    /// The desktop's handle for putting the window back where it was.
    place: ?*hostscale.Place = null,
    /// Where the tab bar shows the note about a release, in buffer pixels
    /// (both 0: not shown). A click there acts on it.
    note_x0: i32 = 0,
    note_x1: i32 = 0,
    /// Where the palette's button begins in the bar (in pixels): at its key
    /// when that is written beside it.
    button_x0: i32 = 0,
    /// What the window is known by: the id never changes, the name is the
    /// user's to choose.
    id_buf: [64]u8 = undefined,
    id_len: usize = 0,
    name_buf: [64]u8 = undefined,
    name_len: usize = 0,
    /// Shared: bumped on every change to what the window holds; the higher
    /// one wins, the time breaks ties.
    rev: u64 = 0,
    at: u64 = 0,
    /// What the window held when it was last given a revision (0: not yet).
    shared_hash: u64 = 0,
    /// Deleted on another machine: lives on here until closed, shared no more.
    dropped: bool = false,
    /// It shows the list of the workspace's windows and is none of them
    /// (yet): no tabs, nothing of it is saved or shared.
    listing: bool = false,
    /// A one-time window: its terminals run their programs directly, with
    /// no session behind them. Nothing of it is saved or shared (it is
    /// `dropped` too), and what runs in it ends when it closes.
    once: bool = false,
    /// The title last given to the desktop.
    title: [200]u8 = undefined,
    title_len: usize = 0,
    /// Where the panes are, below the tab bar.
    content: wlr.Box = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    /// The size a pending output change will have (0: none pending).
    next_w: i32 = 0,
    next_h: i32 = 0,
    logical_w: i32 = 0,
    logical_h: i32 = 0,

    frame: wl.Listener(*wlr.Output) = .init(handleFrame),
    request_state: wl.Listener(*wlr.Output.event.RequestState) = .init(handleRequestState),
    destroy: wl.Listener(*wlr.Output) = .init(handleDestroy),

    /// The ground of its tab bar, and of the tab shown.
    fn barColour(window: *const Window) Rgb {
        return if (window.once) look.bar_once else look.bar;
    }

    fn dimColour(window: *const Window) Rgb {
        return if (window.once) look.dim_once else look.fg_dim;
    }

    fn tabColour(window: *const Window) Rgb {
        return if (window.once) look.tab_once else look.tab_active;
    }

    fn currentTab(window: *Window) ?*Tab {
        if (window.tabs.items.len == 0) return null;
        return window.tabs.items[window.cur];
    }

    fn handleFrame(listener: *wl.Listener(*wlr.Output), _: *wlr.Output) void {
        const window: *Window = @fieldParentPtr("frame", listener);
        const scene_output = window.server.scene.getSceneOutput(window.wlr_output).?;
        _ = scene_output.commit(null);
        var now = timestamp();
        scene_output.sendFrameDone(&now);
    }

    fn handleRequestState(
        listener: *wl.Listener(*wlr.Output.event.RequestState),
        event: *wlr.Output.event.RequestState,
    ) void {
        const window: *Window = @fieldParentPtr("request_state", listener);
        const st = event.state;
        if (!(st.committed.mode and st.mode_type == .custom)) {
            _ = window.wlr_output.commitState(st);
            window.server.arrange(window);
            return;
        }
        const o = window.wlr_output;
        if (window.host != null) {
            // The outer compositor speaks in its own units. A request that
            // repeats the current buffer size is "keep it as it is".
            if (st.custom_mode.width != o.width or st.custom_mode.height != o.height) {
                window.logical_w = st.custom_mode.width;
                window.logical_h = st.custom_mode.height;
            }
            window.commitMode();
        } else {
            const scale = window.server.scale;
            window.commitSize(
                st.custom_mode.width,
                st.custom_mode.height,
                @intFromFloat(@as(f32, @floatFromInt(st.custom_mode.width)) / scale),
                @intFromFloat(@as(f32, @floatFromInt(st.custom_mode.height)) / scale),
            );
        }
    }

    /// Size the buffer for the current scale; the outer window keeps its size.
    fn id(window: *const Window) []const u8 {
        return window.id_buf[0..window.id_len];
    }

    fn setId(window: *Window, new: []const u8) void {
        if (!idOk(new)) return;
        if (window.place) |p| if (window.server.host_scale) |hs| hostscale.placeRename(hs, p, new);
        @memcpy(window.id_buf[0..new.len], new);
        window.id_len = new.len;
    }

    fn name(window: *const Window) []const u8 {
        return window.name_buf[0..window.name_len];
    }

    fn setName(window: *Window, new: []const u8) void {
        const n = @min(new.len, window.name_buf.len);
        @memcpy(window.name_buf[0..n], new[0..n]);
        window.name_len = n;
    }

    fn commitMode(window: *Window) void {
        const scale = window.server.scale;
        if (window.host) |h| h.setLogicalSize(window.logical_w, window.logical_h);
        window.commitSize(
            @intFromFloat(@round(@as(f32, @floatFromInt(window.logical_w)) * scale)),
            @intFromFloat(@round(@as(f32, @floatFromInt(window.logical_h)) * scale)),
            window.logical_w,
            window.logical_h,
        );
    }

    /// Change the output to W x H pixels, showing LW x LH. The new size goes
    /// out together with a frame drawn for it: a size change on its own makes
    /// wlroots show an empty (black) buffer until the next frame.
    fn commitSize(window: *Window, w: i32, h: i32, lw: i32, lh: i32) void {
        const server = window.server;
        var state = wlr.Output.State.init();
        defer state.finish();
        state.setCustomMode(w, h, 0);
        state.setScale(server.scale);

        window.next_w = lw;
        window.next_h = lh;
        server.arrange(window);
        if (server.scene.getSceneOutput(window.wlr_output)) |scene_output| {
            _ = scene_output.buildState(&state, null);
        }
        _ = window.wlr_output.commitState(&state);
        window.next_w = 0;
        window.next_h = 0;
        server.arrange(window);
    }

    fn attachHost(window: *Window) void {
        const server = window.server;
        const hs = server.host_scale orelse return;
        if (window.host != null or !hs.ready() or !window.wlr_output.isWl()) return;
        window.host = hostscale.Surface.create(hs, window.wlr_output.wlGetSurface(), window, onHostScale) catch return;
        if (cfg.blur) _ = hostscale.blurBehind(hs, window.wlr_output.wlGetSurface());
        // Until now the buffer size was the window size.
        window.logical_w = @intFromFloat(@round(@as(f32, @floatFromInt(window.wlr_output.width)) / server.scale));
        window.logical_h = @intFromFloat(@round(@as(f32, @floatFromInt(window.wlr_output.height)) / server.scale));
        window.commitMode();
    }

    fn onHostScale(ctx: *anyopaque, scale: f32) void {
        const window: *Window = @ptrCast(@alignCast(ctx));
        const server = window.server;
        if (server.scale_forced or scale == server.scale) return;
        server.scale = scale;
        if (server.font) |f| f.deinit();
        server.font = null;
        if (server.key_font) |f| f.deinit();
        server.key_font = null;
        server.cursor_mgr.load(scale) catch {};
        for (server.windows.items) |w| {
            w.commitMode();
            server.arrange(w);
        }
    }

    fn handleDestroy(listener: *wl.Listener(*wlr.Output), _: *wlr.Output) void {
        const window: *Window = @fieldParentPtr("destroy", listener);
        window.server.windowGone(window);
    }
};

// ---------------------------------------------------------------- actions

const Action = union(enum) {
    new_tab,
    close_tab,
    next_tab,
    prev_tab,
    goto_tab: usize,
    last_tab,
    split: Dir,
    focus: Side,
    zoom,
    new_window,
    new_once_window,
    close_window,
    window_list,
    palette,
    /// The palette, already at a question: a name, a yes, or a choice.
    palette_at: PaletteStart,
    move_tab_new,
    reconnect,
    next_attention,
    quit,
};

const PaletteStart = enum { rename_window, delete_window, move_tab };

const Mods = packed struct(u4) { ctrl: bool = false, shift: bool = false, alt: bool = false, logo: bool = false };

const Binding = struct { mods: Mods, sym: xkb.Keysym, action: Action };

fn sym(comptime name: [:0]const u8) xkb.Keysym {
    return @field(xkb.Keysym, name);
}

// Ghostty's Linux defaults, as the earlier teleportty and wm-term used.
const default_bindings = [_]Binding{
    .{ .mods = .{ .ctrl = true, .shift = true }, .sym = sym("t"), .action = .new_tab },
    .{ .mods = .{ .ctrl = true, .shift = true }, .sym = sym("w"), .action = .close_tab },
    .{ .mods = .{ .ctrl = true, .shift = true }, .sym = sym("o"), .action = .{ .split = .right } },
    .{ .mods = .{ .ctrl = true, .shift = true }, .sym = sym("e"), .action = .{ .split = .down } },
    .{ .mods = .{ .ctrl = true, .shift = true }, .sym = sym("Return"), .action = .zoom },
    .{ .mods = .{ .ctrl = true, .shift = true }, .sym = sym("q"), .action = .quit },
    .{ .mods = .{ .ctrl = true, .shift = true }, .sym = sym("n"), .action = .new_window },
    .{ .mods = .{ .alt = true }, .sym = sym("F4"), .action = .close_window },
    .{ .mods = .{ .ctrl = true, .alt = true }, .sym = sym("w"), .action = .close_window },
    .{ .mods = .{ .ctrl = true, .shift = true }, .sym = sym("l"), .action = .window_list },
    .{ .mods = .{ .ctrl = true, .shift = true }, .sym = sym("p"), .action = .palette },
    .{ .mods = .{ .ctrl = true, .shift = true }, .sym = sym("a"), .action = .next_attention },
    .{ .mods = .{ .ctrl = true }, .sym = sym("Page_Down"), .action = .next_tab },
    .{ .mods = .{ .ctrl = true }, .sym = sym("Page_Up"), .action = .prev_tab },
    .{ .mods = .{ .ctrl = true }, .sym = sym("Tab"), .action = .next_tab },
    .{ .mods = .{ .ctrl = true, .shift = true }, .sym = sym("Tab"), .action = .prev_tab },
    .{ .mods = .{ .ctrl = true, .shift = true }, .sym = sym("Right"), .action = .next_tab },
    .{ .mods = .{ .ctrl = true, .shift = true }, .sym = sym("Left"), .action = .prev_tab },
    .{ .mods = .{ .ctrl = true, .alt = true }, .sym = sym("Left"), .action = .{ .focus = .left } },
    .{ .mods = .{ .ctrl = true, .alt = true }, .sym = sym("Right"), .action = .{ .focus = .right } },
    .{ .mods = .{ .ctrl = true, .alt = true }, .sym = sym("Up"), .action = .{ .focus = .up } },
    .{ .mods = .{ .ctrl = true, .alt = true }, .sym = sym("Down"), .action = .{ .focus = .down } },
    .{ .mods = .{ .alt = true }, .sym = sym("1"), .action = .{ .goto_tab = 0 } },
    .{ .mods = .{ .alt = true }, .sym = sym("2"), .action = .{ .goto_tab = 1 } },
    .{ .mods = .{ .alt = true }, .sym = sym("3"), .action = .{ .goto_tab = 2 } },
    .{ .mods = .{ .alt = true }, .sym = sym("4"), .action = .{ .goto_tab = 3 } },
    .{ .mods = .{ .alt = true }, .sym = sym("5"), .action = .{ .goto_tab = 4 } },
    .{ .mods = .{ .alt = true }, .sym = sym("6"), .action = .{ .goto_tab = 5 } },
    .{ .mods = .{ .alt = true }, .sym = sym("7"), .action = .{ .goto_tab = 6 } },
    .{ .mods = .{ .alt = true }, .sym = sym("8"), .action = .{ .goto_tab = 7 } },
    .{ .mods = .{ .alt = true }, .sym = sym("9"), .action = .last_tab },
};

var bindings: std.ArrayList(Binding) = .empty;

/// The defaults with the `[keys]` of the settings laid over them.
fn setupBindings() void {
    bindings.appendSlice(gpa, &default_bindings) catch {};
    for (cfg.keys.items) |k| {
        const trigger = parseKey(k.key) orelse {
            std.debug.print("teleportty-wl: [keys] \"{s}\": not a key\n", .{k.key});
            continue;
        };
        var i: usize = 0;
        while (i < bindings.items.len) {
            const b = bindings.items[i];
            if (b.sym == trigger.sym and @as(u4, @bitCast(b.mods)) == @as(u4, @bitCast(trigger.mods))) {
                _ = bindings.orderedRemove(i);
            } else i += 1;
        }
        if (std.mem.eql(u8, k.action, "none")) continue;
        const action = parseConfigAction(k.action) orelse {
            std.debug.print("teleportty-wl: [keys] \"{s}\" = \"{s}\": no such action here\n", .{ k.key, k.action });
            continue;
        };
        bindings.append(gpa, .{ .mods = trigger.mods, .sym = trigger.sym, .action = action }) catch {};
    }
}

/// "ctrl+shift+d", "alt+pageup", "f5".
fn parseKey(spec: []const u8) ?struct { mods: Mods, sym: xkb.Keysym } {
    var mods: Mods = .{};
    var key: ?[]const u8 = null;
    var it = std.mem.tokenizeScalar(u8, spec, '+');
    while (it.next()) |raw| {
        var lower_buf: [32]u8 = undefined;
        if (raw.len > lower_buf.len) return null;
        const tok = std.ascii.lowerString(&lower_buf, std.mem.trim(u8, raw, " "));
        const eq = std.mem.eql;
        if (eq(u8, tok, "ctrl") or eq(u8, tok, "control")) {
            mods.ctrl = true;
        } else if (eq(u8, tok, "shift")) {
            mods.shift = true;
        } else if (eq(u8, tok, "alt")) {
            mods.alt = true;
        } else if (eq(u8, tok, "super") or eq(u8, tok, "logo")) {
            mods.logo = true;
        } else {
            if (key != null) return null;
            key = raw;
        }
    }
    const k = std.mem.trim(u8, key orelse return null, " ");
    const names = [_][2][]const u8{
        .{ "pageup", "Page_Up" },   .{ "pagedown", "Page_Down" }, .{ "enter", "Return" },
        .{ "return", "Return" },    .{ "left", "Left" },          .{ "right", "Right" },
        .{ "up", "Up" },            .{ "down", "Down" },          .{ "tab", "Tab" },
        .{ "space", "space" },      .{ "escape", "Escape" },      .{ "backspace", "BackSpace" },
        .{ "home", "Home" },        .{ "end", "End" },            .{ "insert", "Insert" },
        .{ "delete", "Delete" },
    };
    var name_buf: [40]u8 = undefined;
    var name: [:0]const u8 = std.fmt.bufPrintSentinel(&name_buf, "{s}", .{k}, 0) catch return null;
    for (names) |n| {
        if (std.ascii.eqlIgnoreCase(k, n[0])) {
            name = std.fmt.bufPrintSentinel(&name_buf, "{s}", .{n[1]}, 0) catch return null;
            break;
        }
    }
    const s = xkb.Keysym.fromName(name, .case_insensitive);
    if (s == .NoSymbol) return null;
    if (@as(u4, @bitCast(mods)) == 0) {
        // A bare key is only taken for function keys.
        const v = @intFromEnum(s);
        if (v < @intFromEnum(xkb.Keysym.F1) or v > @intFromEnum(xkb.Keysym.F12)) return null;
    }
    return .{ .mods = mods, .sym = s };
}

/// Action names of the settings file (those of the earlier teleportty).
fn parseConfigAction(text_: []const u8) ?Action {
    var it = std.mem.tokenizeAny(u8, text_, " \t:");
    const cmd = it.next() orelse return null;
    const arg = it.next() orelse "";
    const eq = std.mem.eql;
    if (eq(u8, cmd, "new_tab")) return .new_tab;
    if (eq(u8, cmd, "close_tab")) return .close_tab;
    if (eq(u8, cmd, "next_tab")) return .next_tab;
    if (eq(u8, cmd, "previous_tab")) return .prev_tab;
    if (eq(u8, cmd, "last_tab")) return .last_tab;
    if (eq(u8, cmd, "toggle_split_zoom")) return .zoom;
    if (eq(u8, cmd, "new_window")) return .new_window;
    if (eq(u8, cmd, "new_once_window")) return .new_once_window;
    if (eq(u8, cmd, "quit")) return .quit;
    if (eq(u8, cmd, "close_window")) return .close_window;
    if (eq(u8, cmd, "window_list") or eq(u8, cmd, "open_window")) return .window_list;
    if (eq(u8, cmd, "rename_window")) return .{ .palette_at = .rename_window };
    if (eq(u8, cmd, "delete_window")) return .{ .palette_at = .delete_window };
    if (eq(u8, cmd, "move_tab")) return if (eq(u8, arg, "new")) .move_tab_new else .{ .palette_at = .move_tab };
    if (eq(u8, cmd, "reconnect")) return .reconnect;
    if (eq(u8, cmd, "next_attention")) return .next_attention;
    if (eq(u8, cmd, "palette") or eq(u8, cmd, "toggle_command_palette")) return .palette;
    if (eq(u8, cmd, "goto_tab")) {
        const n = std.fmt.parseInt(usize, arg, 10) catch return null;
        return if (n == 0) null else .{ .goto_tab = n - 1 };
    }
    if (eq(u8, cmd, "new_split")) {
        if (eq(u8, arg, "right")) return .{ .split = .right };
        if (eq(u8, arg, "down")) return .{ .split = .down };
        return null;
    }
    if (eq(u8, cmd, "goto_split")) return .{ .focus = std.meta.stringToEnum(Side, arg) orelse return null };
    return null;
}

fn parseAction(line: []const u8) ?Action {
    var it = std.mem.tokenizeAny(u8, line, " \t\r\n");
    const cmd = it.next() orelse return null;
    const arg = it.next() orelse "";
    const eq = std.mem.eql;
    if (eq(u8, cmd, "new-tab")) return .new_tab;
    if (eq(u8, cmd, "close-tab")) return .close_tab;
    if (eq(u8, cmd, "next-tab")) return .next_tab;
    if (eq(u8, cmd, "prev-tab")) return .prev_tab;
    if (eq(u8, cmd, "last-tab")) return .last_tab;
    if (eq(u8, cmd, "zoom")) return .zoom;
    if (eq(u8, cmd, "quit")) return .quit;
    if (eq(u8, cmd, "new-window")) return .new_window;
    if (eq(u8, cmd, "close-window")) return .close_window;
    if (eq(u8, cmd, "window-list")) return .window_list;
    if (eq(u8, cmd, "palette")) return .palette;
    if (eq(u8, cmd, "reconnect")) return .reconnect;
    if (eq(u8, cmd, "next-attention")) return .next_attention;
    if (eq(u8, cmd, "goto-tab")) {
        const n = std.fmt.parseInt(usize, arg, 10) catch return null;
        if (n == 0) return null;
        return .{ .goto_tab = n - 1 };
    }
    if (eq(u8, cmd, "split")) {
        if (eq(u8, arg, "right")) return .{ .split = .right };
        if (eq(u8, arg, "down")) return .{ .split = .down };
        return null;
    }
    if (eq(u8, cmd, "focus")) {
        return .{ .focus = std.meta.stringToEnum(Side, arg) orelse return null };
    }
    return null;
}

// ---------------------------------------------------------------- server

const Server = struct {
    wl_server: *wl.Server,
    backend: *wlr.Backend,
    renderer: *wlr.Renderer,
    allocator: *wlr.Allocator,
    scene: *wlr.Scene,

    output_layout: *wlr.OutputLayout,
    scene_output_layout: *wlr.SceneOutputLayout,
    new_output: wl.Listener(*wlr.Output) = .init(newOutput),

    xdg_shell: *wlr.XdgShell,
    new_xdg_toplevel: wl.Listener(*wlr.XdgToplevel) = .init(newXdgToplevel),
    new_xdg_popup: wl.Listener(*wlr.XdgPopup) = .init(newXdgPopup),
    decoration_mgr: *wlr.XdgDecorationManagerV1,
    new_decoration: wl.Listener(*wlr.XdgToplevelDecorationV1) = .init(newDecoration),

    seat: *wlr.Seat,
    new_input: wl.Listener(*wlr.InputDevice) = .init(newInput),
    request_set_cursor: wl.Listener(*wlr.Seat.event.RequestSetCursor) = .init(requestSetCursor),
    request_set_selection: wl.Listener(*wlr.Seat.event.RequestSetSelection) = .init(requestSetSelection),
    request_set_primary_selection: wl.Listener(*wlr.Seat.event.RequestSetPrimarySelection) = .init(requestSetPrimarySelection),
    keyboards: wl.list.Head(Keyboard, .link) = undefined,
    /// Key repeat told to the terminals: keys a second, after milliseconds.
    /// The desktop's, once it has said (onHostRepeat).
    repeat_rate: i32 = 25,
    repeat_delay: i32 = 600,

    cursor: *wlr.Cursor,
    cursor_mgr: *wlr.XcursorManager,
    cursor_motion: wl.Listener(*wlr.Pointer.event.Motion) = .init(cursorMotion),
    cursor_motion_absolute: wl.Listener(*wlr.Pointer.event.MotionAbsolute) = .init(cursorMotionAbsolute),
    cursor_button: wl.Listener(*wlr.Pointer.event.Button) = .init(cursorButton),
    cursor_axis: wl.Listener(*wlr.Pointer.event.Axis) = .init(cursorAxis),
    cursor_frame: wl.Listener(*wlr.Cursor) = .init(cursorFrame),

    virtual_keyboard_mgr: *wlr.VirtualKeyboardManagerV1,
    new_virtual_keyboard: wl.Listener(*wlr.VirtualKeyboardV1) = .init(newVirtualKeyboard),
    /// Where the next window stands in the space the windows share (see
    /// createWindow); a place is not used twice.
    next_place_x: i32 = 0,
    /// Above every pane: input-method popups.
    overlay: *wlr.SceneTree,
    ime: Ime = undefined,
    clip: ?*Clip = null,
    host_scale: ?*hostscale.HostScale = null,
    /// TELEPORTTY_SCALE was given: do not follow the desktop.
    scale_forced: bool = false,

    /// Open windows; `current` is the one the keyboard is in.
    windows: std.ArrayList(*Window) = .empty,
    current: ?*Window = null,
    /// Windows closed during this run, as they are written to the state:
    /// their sessions live on and they come back at the next start.
    detached: std.ArrayList([]u8) = .empty,
    /// Window records waiting for an output to be shown on, in order.
    to_open: std.ArrayList([]u8) = .empty,
    /// The id of the window being opened, and the desktop's handle for it
    /// (placeNext), until createWindow takes them.
    next_id: [64]u8 = undefined,
    next_id_len: usize = 0,
    next_place: ?*hostscale.Place = null,
    /// The windows opening now are those of the last run: each goes back to
    /// where it was on the desktop. (A window opened by name, or later,
    /// opens where the user is.)
    place_back: bool = false,
    /// The list of closed windows, while it is on screen.
    chooser: ?Chooser = null,
    palette: ?Palette = null,
    /// A tab on its way to a window that is being opened for it.
    moving: ?*Tab = null,

    // Sharing (see the "sharing" section below).
    ws: Workspace = .{},
    /// Windows deleted from the workspace; a deletion is final.
    deleted: std.ArrayList(Deleted) = .empty,
    /// The windows of the workspace (their ids) in the order they are
    /// listed in, whether open here or not. Shared, in the index.
    order: std.ArrayList([]u8) = .empty,
    sync: ?*syncmod.Sync = null,
    /// The helper has told us everything the relays held when it started.
    sync_ready: bool = false,
    sync_timer: ?*wl.EventSource = null,
    sync_restart: ?*wl.EventSource = null,
    sync_fails: u32 = 0,
    /// Per d-tag, the newest stamp (revision, time) known to be on the relays.
    seen: std.StringHashMapUnmanaged([2]u64) = .empty,
    /// When each session was last looked at, by "HOST/SESSION" (see "last
    /// viewed" below).
    viewed: std.StringHashMapUnmanaged(Viewed) = .empty,
    /// The time of the newest such document known to be on the relays.
    viewed_at: u64 = 0,
    viewed_timer: ?*wl.EventSource = null,
    blink_timer: ?*wl.EventSource = null,
    blinking: bool = false,
    callout: ?Callout = null,
    callout_timer: ?*wl.EventSource = null,
    /// The tab the pointer is on, since when, and whether a click or a key
    /// has said that its callout is not wanted now.
    hover_tab: ?*Tab = null,
    hover_at: i64 = 0,
    hover_quiet: bool = false,
    pointer_at: i64 = 0,
    /// When that timer fires (unix time; 0: it is not set).
    viewed_due: u64 = 0,
    /// What the helper last said about a publish: accepted by N of M relays.
    sync_ok: u32 = 0,
    sync_of: u32 = 0,
    /// Started for a workspace this machine has nothing of yet: its first
    /// window takes the place of the one made at start.
    adopt_first: bool = false,
    closed_by_key_at: i64 = 0,
    /// The child that looks for (or fetches) a newer release, while it runs.
    updater: ?*syncmod.Sync = null,
    update_timer: ?*wl.EventSource = null,
    update_state: enum { none, available, installed } = .none,
    update_version: [24]u8 = undefined,
    update_version_len: usize = 0,
    update_error: [160]u8 = undefined,
    update_error_len: usize = 0,
    /// The updater that runs was asked for the development builds
    /// (`msg update check|apply --dev`), and what the last such one found:
    /// said by `msg update` only, never in the tab bar or the palette.
    update_dev: bool = false,
    dev_found: [40]u8 = undefined,
    dev_found_len: usize = 0,
    /// Start again once everything is put away (after an update).
    restart: bool = false,
    /// The next window that comes is for the list of windows.
    list_next: bool = false,
    /// ... which is shown once the relays have told what there is.
    list_wait: bool = false,
    /// The window to open then instead, if it is among them.
    want_window: ?[]const u8 = null,
    /// The next new window is a one-time window.
    pending_once: bool = false,
    /// The number the next one-time terminal is known by (`~N`).
    next_once: u32 = 1,
    /// The name the next new window gets.
    pending_name: [64]u8 = undefined,
    pending_name_len: usize = 0,
    /// The sessions of this machine the next window is to show, a tab each,
    /// names apart by spaces ("": one new session, as ever).
    pending_sessions: []const u8 = "",
    wl_backend: ?*wlr.Backend = null,
    host_keymap: ?*xkb.Keymap = null,
    /// False while the desktop's keyboard is in some other program's window.
    host_focused: bool = true,
    /// A divider being dragged with the mouse.
    drag: ?Drag = null,
    activation: *wlr.XdgActivationV1,
    request_activate: wl.Listener(*wlr.XdgActivationV1.event.RequestActivate) = .init(requestActivate),
    headless_backend: ?*wlr.Backend = null,
    active: ?*Toplevel = null,
    entered: bool = false,
    scale: f32 = 1,
    font: ?text.Font = null,
    /// The font of the key caps in the bar.
    key_font: ?text.Font = null,
    /// The window whose palette button the pointer is on.
    hover_button: ?*Window = null,

    prefix: []const u8 = "teleportty",
    foot_socket: [:0]const u8 = "",
    foot_ready: bool = false,
    foot_timer: ?*wl.EventSource = null,
    foot_waited_ms: u32 = 0,

    /// The window's layout on disk: read at start, rewritten after changes.
    state_path: [:0]const u8 = "",
    saved: ?std.json.Parsed(std.json.Value) = null,
    last_saved: []u8 = &.{},
    save_timer: ?*wl.EventSource = null,
    /// Leaving: windows disappearing now are not sessions that ended.
    leaving: bool = false,

    ipc_fd: posix.fd_t = -1,
    /// Terminals' output passes through the relay thread.
    relay: bool = false,
    next_pane_id: u32 = 1,
    ipc_path: [:0]const u8 = "",

    fn init(server: *Server) !void {
        const wl_server = try wl.Server.create();
        const loop = wl_server.getEventLoop();

        // Terminals draw into shared memory; compositing them on the CPU keeps
        // this process free of a GL context. WLR_RENDERER overrides.
        _ = setenv("WLR_RENDERER", "pixman", 0);

        const backend = try wlr.Backend.autocreate(loop, null);
        const renderer = try wlr.Renderer.autocreate(backend);
        const output_layout = try wlr.OutputLayout.create(wl_server);
        const scene = try wlr.Scene.create();
        server.* = .{
            .wl_server = wl_server,
            .backend = backend,
            .renderer = renderer,
            .allocator = try wlr.Allocator.autocreate(backend, renderer),
            .scene = scene,
            .output_layout = output_layout,
            .scene_output_layout = try scene.attachOutputLayout(output_layout),
            .xdg_shell = try wlr.XdgShell.create(wl_server, 2),
            .decoration_mgr = try wlr.XdgDecorationManagerV1.create(wl_server),
            .activation = try wlr.XdgActivationV1.create(wl_server),
            .seat = try wlr.Seat.create(wl_server, "default"),
            .cursor = try wlr.Cursor.create(),
            .cursor_mgr = try wlr.XcursorManager.create(null, 24),
            .virtual_keyboard_mgr = try wlr.VirtualKeyboardManagerV1.create(wl_server),
            .overlay = try scene.tree.createSceneTree(),
        };
        try server.ime.init(wl_server, server.seat, server.overlay);
        server.ime.outside = .{ .ctx = server, .show = imePanelShow, .hide = imePanelHide };
        server.virtual_keyboard_mgr.events.new_virtual_keyboard.add(&server.new_virtual_keyboard);

        // Nested in a desktop: share its clipboard.
        if (backend.isMulti()) {
            backend.multiForEachBackend(*Server, startClip, server);
        } else {
            startClip(backend, server);
        }

        if (cfg.scale) |v| {
            server.scale = v;
            server.scale_forced = true;
        }
        if (getenv("TELEPORTTY_SCALE")) |s| {
            const v = std.fmt.parseFloat(f32, s) catch 1;
            if (v >= 0.5 and v <= 4) {
                server.scale = v;
                server.scale_forced = true;
            }
        }
        if (getenv("TELEPORTTY_PREFIX")) |p| {
            if (validName(p)) server.prefix = try gpa.dupe(u8, p);
        }

        server.loadState();
        server.save_timer = try loop.addTimer(*Server, saveTimer, server);
        server.sync_timer = try loop.addTimer(*Server, syncTimer, server);
        server.sync_restart = try loop.addTimer(*Server, syncRestart, server);
        server.viewed_timer = try loop.addTimer(*Server, viewedTimer, server);
        server.blink_timer = try loop.addTimer(*Server, blinkTimer, server);
        server.callout_timer = try loop.addTimer(*Server, calloutTimer, server);
        server.update_timer = try loop.addTimer(*Server, updateTimer, server);
        if (server.updatesOn()) server.update_timer.?.timerUpdate(5000) catch {};
        _ = try loop.addSignal(*Server, @intFromEnum(posix.SIG.TERM), onSignal, server);
        _ = try loop.addSignal(*Server, @intFromEnum(posix.SIG.INT), onSignal, server);

        try server.renderer.initServer(wl_server);

        _ = try wlr.Compositor.create(wl_server, 6, server.renderer);
        _ = try wlr.Subcompositor.create(wl_server);
        _ = try wlr.DataDeviceManager.create(wl_server);
        _ = try wlr.PrimarySelectionDeviceManagerV1.create(wl_server);
        _ = try wlr.Viewporter.create(wl_server);
        _ = try wlr.FractionalScaleManagerV1.create(wl_server, 1);
        _ = try wlr.XdgOutputManagerV1.create(wl_server, output_layout);
        // Lets grim take a picture of the inside (used by the tests).
        _ = try wlr.ScreencopyManagerV1.create(wl_server);
        // wl-copy / wl-paste inside a pane.
        _ = try wlr.DataControlManagerV1.create(wl_server);
        _ = try wlr.ExtDataControlManagerV1.create(wl_server, 1);

        server.backend.events.new_output.add(&server.new_output);
        server.xdg_shell.events.new_toplevel.add(&server.new_xdg_toplevel);
        server.xdg_shell.events.new_popup.add(&server.new_xdg_popup);
        server.decoration_mgr.events.new_toplevel_decoration.add(&server.new_decoration);
        server.activation.events.request_activate.add(&server.request_activate);

        server.backend.events.new_input.add(&server.new_input);
        server.seat.events.request_set_cursor.add(&server.request_set_cursor);
        server.seat.events.request_set_selection.add(&server.request_set_selection);
        server.seat.events.request_set_primary_selection.add(&server.request_set_primary_selection);
        server.keyboards.init();

        server.cursor.attachOutputLayout(server.output_layout);
        try server.cursor_mgr.load(server.scale);
        server.cursor.events.motion.add(&server.cursor_motion);
        server.cursor.events.motion_absolute.add(&server.cursor_motion_absolute);
        server.cursor.events.button.add(&server.cursor_button);
        server.cursor.events.axis.add(&server.cursor_axis);
        server.cursor.events.frame.add(&server.cursor_frame);
    }

    fn startClip(backend: *wlr.Backend, server: *Server) void {
        if (backend.isHeadless()) server.headless_backend = backend;
        if (!backend.isWl() or server.clip != null) return;
        server.wl_backend = backend;
        server.clip = Clip.create(server.wl_server, server.seat, backend.wlGetRemoteServer()) catch |err| blk: {
            log.err("clipboard sharing is off: {}", .{err});
            break :blk null;
        };
        if (!server.scale_forced) {
            server.host_scale = hostscale.HostScale.create(backend.wlGetRemoteServer(), server, onHostReady, onHostFocus, onHostKeymap, onHostRepeat) catch null;
        }
    }

    fn onHostReady(ctx: *anyopaque) void {
        const server: *Server = @ptrCast(@alignCast(ctx));
        for (server.windows.items) |window| window.attachHost();
    }

    /// The outer desktop moved its keyboard focus to one of our windows.
    fn onHostFocus(ctx: *anyopaque, surface: ?*anyopaque) void {
        const server: *Server = @ptrCast(@alignCast(ctx));
        const s = surface orelse {
            // Somebody else's window has the keyboard now: the terminal
            // shows itself unfocused, and its bell counts as unseen.
            server.host_focused = false;
            server.syncFocus();
            return;
        };
        for (server.windows.items) |window| {
            if (!window.wlr_output.isWl()) continue;
            if (@as(*anyopaque, @ptrCast(window.wlr_output.wlGetSurface())) != s) continue;
            server.host_focused = true;
            server.current = window;
            server.syncFocus();
            return;
        }
    }

    /// A terminal asks for attention: foot does when its bell rings while it
    /// is not focused.
    fn requestActivate(
        listener: *wl.Listener(*wlr.XdgActivationV1.event.RequestActivate),
        event: *wlr.XdgActivationV1.event.RequestActivate,
    ) void {
        const server: *Server = @fieldParentPtr("request_activate", listener);
        var panes: std.ArrayList(*Pane) = .empty;
        defer panes.deinit(gpa);
        server.allPanes(&panes);
        for (panes.items) |pane| {
            const t = pane.toplevel orelse continue;
            if (t.xdg_toplevel.base.surface != event.surface) continue;
            if (server.active == t) return;
            const window = pane.tab.window;
            pane.bell = true;
            pane.bell_at = nowMs();
            server.drawBar(window);
            // The desktop is told too, unless the user is in this very window.
            if (server.host_focused and server.current == window) return;
            const hs = server.host_scale orelse return;
            if (window.wlr_output.isWl()) hostscale.attention(hs, window.wlr_output.wlGetSurface());
            return;
        }
    }

    /// The keys arrive as the desktop's key codes, so they are read with the
    /// desktop's keymap, unless the configuration names a layout.
    fn onHostKeymap(ctx: *anyopaque, fd: i32, size: u32) void {
        const server: *Server = @ptrCast(@alignCast(ctx));
        defer _ = std.c.close(fd);
        if (cfg.xkb_layout != null or size == 0) return;
        const mem = std.c.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0);
        if (mem == std.c.MAP_FAILED) return;
        defer _ = std.c.munmap(@alignCast(mem), size);
        const context = xkb.Context.new(.no_flags) orelse return;
        defer context.unref();
        const keymap = xkb.Keymap.newFromBuffer(context, @ptrCast(mem), size - 1, .text_v1, .no_flags) orelse return;
        if (server.host_keymap) |old| old.unref();
        server.host_keymap = keymap;
        var it = server.keyboards.iterator(.forward);
        while (it.next()) |kb| {
            if (!kb.virtual and kb.device.isWl()) _ = kb.device.toKeyboard().setKeymap(keymap);
        }
    }

    /// The desktop's key repeat, for every keyboard here: the terminals do
    /// the repeating themselves, at the rate they are told.
    fn onHostRepeat(ctx: *anyopaque, rate: i32, delay: i32) void {
        const server: *Server = @ptrCast(@alignCast(ctx));
        if (rate < 0 or delay < 0) return;
        server.repeat_rate = rate;
        server.repeat_delay = delay;
        var it = server.keyboards.iterator(.forward);
        while (it.next()) |kb| kb.device.toKeyboard().setRepeatInfo(rate, delay);
    }

    /// The window that was in use goes to the end of those to open.
    fn openLast(server: *Server) void {
        if (open_last_len == 0) return;
        const id = open_last_buf[0..open_last_len];
        var buf: [64]u8 = undefined;
        for (server.to_open.items, 0..) |record, i| {
            if (!std.mem.eql(u8, recordId(record, &buf), id)) continue;
            server.to_open.appendAssumeCapacity(server.to_open.orderedRemove(i));
            break;
        }
        open_last_len = 0;
    }

    fn sessionPath(server: *Server, buf: []u8) ?[:0]const u8 {
        if (server.state_path.len == 0) return null;
        return std.fmt.bufPrintSentinel(buf, "{s}.desktop-session", .{server.state_path}, 0) catch null;
    }

    /// Open the desktop's record of where the windows were, if it keeps one
    /// (xdg-session-management): under the name it gave last time.
    fn placesStart(server: *Server) void {
        const hs = server.host_scale orelse return;
        // (the desktop's globals have not been read yet)
        _ = hs.display.roundtrip();
        var path_buf: [600]u8 = undefined;
        var id_buf: [129]u8 = @splat(0);
        var known: ?[*:0]const u8 = null;
        if (server.sessionPath(&path_buf)) |path| {
            const fd = std.c.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
            if (fd >= 0) {
                defer _ = std.c.close(fd);
                const n = std.c.read(fd, &id_buf, id_buf.len - 1);
                if (n > 0) {
                    const text_id = std.mem.trim(u8, id_buf[0..@intCast(n)], " \n");
                    id_buf[text_id.len] = 0;
                    if (text_id.len > 0 and text_id.ptr == @as([*]u8, &id_buf)) known = @ptrCast(&id_buf);
                }
            }
        }
        hostscale.sessionStart(hs, known, onHostSession);
    }

    fn onHostSession(ctx: *anyopaque, id: []const u8) void {
        const server: *Server = @ptrCast(@alignCast(ctx));
        var path_buf: [600]u8 = undefined;
        const path = server.sessionPath(&path_buf) orelse return;
        const fd = std.c.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, @as(std.c.mode_t, 0o600));
        if (fd < 0) return;
        defer _ = std.c.close(fd);
        _ = std.c.write(fd, id.ptr, id.len);
    }

    /// Before a window first shows: settle its id (that of the record it
    /// will hold, or a new one) and give the desktop that name for it.
    fn placeNext(server: *Server, wlr_output: *wlr.Output) void {
        const known = if (!server.list_next and server.to_open.items.len > 0) recordId(server.to_open.items[0], &server.next_id) else "";
        if (known.len > 0) {
            server.next_id_len = known.len;
        } else {
            var random: [8]u8 = undefined;
            _ = std.c.getrandom(&random, random.len, 0);
            server.next_id_len = (std.fmt.bufPrint(&server.next_id, "{x:0>16}", .{std.mem.readInt(u64, &random, .little)}) catch unreachable).len;
        }
        server.next_place = null;
        const hs = server.host_scale orelse return;
        if (!wlr_output.isWl()) return;
        server.next_place = hostscale.place(hs, wlr_output, @sizeOf(wlr.Output), wlr_output.wlGetSurface(), server.next_id[0..server.next_id_len], server.place_back and known.len > 0);
    }

    /// Ask the backend for one more output: it arrives as a new window.
    fn createOutput(server: *Server) void {
        if (server.wl_backend) |b| {
            _ = b.wlOuputCreate() catch log.err("could not open a window", .{});
        } else if (server.headless_backend) |b| {
            _ = b.headlessAddOutput(1200, 760) catch log.err("could not open a window", .{});
        }
    }

    fn deinit(server: *Server) void {
        server.shareStop();
        if (server.ipc_fd >= 0) {
            _ = std.c.close(server.ipc_fd);
            _ = std.c.unlink(server.ipc_path);
            var buf: [600]u8 = undefined;
            if (std.fmt.bufPrintSentinel(&buf, "{s}.reconnect", .{server.ipc_path}, 0)) |z| {
                _ = std.c.unlink(z.ptr);
            } else |_| {}
        }
        server.wl_server.destroyClients();

        if (server.clip) |c| c.deinit();
        server.ime.deinit();
        server.new_virtual_keyboard.link.remove();
        server.new_input.link.remove();
        server.new_output.link.remove();
        server.new_xdg_toplevel.link.remove();
        server.new_xdg_popup.link.remove();
        server.new_decoration.link.remove();
        server.request_activate.link.remove();
        server.request_set_cursor.link.remove();
        server.request_set_selection.link.remove();
        server.request_set_primary_selection.link.remove();
        server.cursor_motion.link.remove();
        server.cursor_motion_absolute.link.remove();
        server.cursor_button.link.remove();
        server.cursor_axis.link.remove();
        server.cursor_frame.link.remove();

        // The desktop notes where each window is as it closes; one that
        // will not come back need not be kept.
        if (server.host_scale) |hs| for (server.windows.items) |w| if (w.place) |p| {
            if (w.listing or w.once or w.tabs.items.len == 0) hostscale.placeDrop(hs, p, true);
            w.place = null;
        };
        server.backend.destroy();
        server.wl_server.destroy();
        if (server.foot_socket.len > 0) _ = std.c.unlink(server.foot_socket);
        if (server.restart) reexec();
    }

    /// Become the installed program again (which may be a newer one), for
    /// the same workspace, with the windows that were open.
    fn reexec() void {
        _ = setenv("TELEPORTTY_RESTORE", "1", 1);
        if (open_last_len > 0) {
            open_last_buf[open_last_len] = 0;
            _ = setenv("TELEPORTTY_RESTORE_LAST", @ptrCast(&open_last_buf), 1);
        }
        if (gpa.dupeSentinel(u8, instanceName(), 0)) |inst| {
            _ = setenv("TELEPORTTY_INSTANCE", inst.ptr, 1);
        } else |_| {}
        // (our own display is gone; the desktop's is the one to open on)
        if (getenv("TELEPORTTY_HOST_DISPLAY")) |host| {
            if (gpa.dupeSentinel(u8, host, 0)) |z| {
                _ = setenv("WAYLAND_DISPLAY", z.ptr, 1);
            } else |_| {}
        } else _ = unsetenv("WAYLAND_DISPLAY");
        const argv = [_:null]?[*:0]const u8{self_exe.ptr};
        _ = execvp(self_exe.ptr, &argv);
        log.err("could not start {s} again", .{self_exe});
    }

    // ------------------------------------------------------------ outputs

    fn newOutput(listener: *wl.Listener(*wlr.Output), wlr_output: *wlr.Output) void {
        const server: *Server = @fieldParentPtr("new_output", listener);

        if (!wlr_output.initRender(server.allocator, server.renderer)) return;

        var state = wlr.Output.State.init();
        defer state.finish();
        state.setEnabled(true);
        // Whether a terminal is translucent is foot's to say, so the window
        // buffer always has alpha (ARGB8888).
        state.setRenderFormat(0x34325241);
        if (wlr_output.preferredMode()) |mode| {
            state.setMode(mode);
        } else {
            const size = if (server.to_open.items.len > 0) recordSize(server.to_open.items[0]) else [2]i32{ 1200, 760 };
            state.setCustomMode(
                @intFromFloat(@as(f32, @floatFromInt(size[0])) * server.scale),
                @intFromFloat(@as(f32, @floatFromInt(size[1])) * server.scale),
                0,
            );
        }
        state.setScale(server.scale);
        // (the window first shows with this commit: its name goes before)
        server.placeNext(wlr_output);
        if (!wlr_output.commitState(&state)) {
            if (server.next_place) |p| hostscale.placeDrop(server.host_scale.?, p, true);
            server.next_place = null;
            return;
        }

        server.createWindow(wlr_output) catch {
            log.err("failed to set up the window", .{});
            wlr_output.destroy();
        };
    }

    fn createWindow(server: *Server, wlr_output: *wlr.Output) !void {
        const window = try gpa.create(Window);
        errdefer gpa.destroy(window);

        const tree = try server.scene.tree.createSceneTree();
        window.* = .{
            .server = server,
            .wlr_output = wlr_output,
            .tree = tree,
            .bg = try tree.createSceneRect(0, 0, &look.bg.floats(1)),
            .bar = try tree.createSceneBuffer(null),
        };
        // Nothing is laid under the panes: how much of the desktop shows
        // through a terminal is foot's to say (alpha in foot.ini). The scene
        // clears what nothing opaque covers to opaque black, so there is one
        // transparent pixel stretched over more than the window and declared
        // opaque: the scene then copies it (alpha 0) and translucent
        // terminals blend over it. Larger than the window so that rounding
        // at a fractional scale never leaves an edge uncovered (an edge would
        // turn the copy into a blend, which is nothing at alpha 0, and the
        // last frame would show through). `bg` is the ground of a window
        // that has no panes (the list of windows).
        {
            window.bg.node.setEnabled(false);
            const px = try text.Canvas.create(1, 1);
            defer px.drop();
            const hole = try tree.createSceneBuffer(&px.base);
            hole.node.lowerToBottom();
            hole.node.setPosition(-8, -8);
            hole.setDestSize(16384, 16384);
            var r: pixman.Region32 = undefined;
            r.initRect(0, 0, 16384, 16384);
            defer r.deinit();
            hole.setOpaqueRegion(&r);
        }
        wlr_output.events.frame.add(&window.frame);
        wlr_output.events.request_state.add(&window.request_state);
        wlr_output.events.destroy.add(&window.destroy);

        if (wlr_output.isWl()) {
            wlr_output.wlSetTitle("teleportty-wl");
            wlr_output.wlSetAppId("teleportty-wl");
        }

        // Each window has a place of its own in the one space they share,
        // far from every other: what a window draws past its edge (the
        // ground below, the lines at the panes' edges) then falls on
        // nothing. Side by side, the ground of a window lay over the last
        // pixels of the window before it and made them transparent.
        const layout_output = try server.output_layout.add(wlr_output, server.next_place_x, 0);
        server.next_place_x +|= window_spacing;
        const scene_output = try server.scene.createSceneOutput(wlr_output);
        server.scene_output_layout.addOutput(layout_output, scene_output);
        window.x = layout_output.x;
        window.y = layout_output.y;
        tree.node.setPosition(window.x, window.y);

        server.overlay.node.raiseToTop();
        try server.windows.append(gpa, window);
        server.current = window;
        window.attachHost();
        window.setId(server.next_id[0..server.next_id_len]);
        window.place = server.next_place;
        server.next_place = null;
        if (server.list_next) {
            server.list_next = false;
            window.listing = true;
            window.dropped = true;
            server.arrange(window);
            if (!server.list_wait) server.showList(window);
            return;
        }
        if (server.pending_once and server.to_open.items.len == 0) {
            // (`dropped`: none of the workspace's, so neither saved nor shared)
            server.pending_once = false;
            window.once = true;
            window.dropped = true;
        } else if (server.to_open.items.len > 0) {
            const record = server.to_open.orderedRemove(0);
            defer gpa.free(record);
            if (std.json.parseFromSlice(std.json.Value, gpa, record, .{ .allocate = .alloc_always })) |parsed| {
                defer parsed.deinit();
                if (parsed.value == .object) server.restore(window, parsed.value.object);
            } else |_| {}
        }
        if (window.name_len == 0 and server.pending_name_len > 0) window.setName(server.pending_name[0..server.pending_name_len]);
        server.pending_name_len = 0;
        // (a one-time window has a name only if it was given one)
        if (window.name_len == 0 and !window.once) server.nameAnew(window);
        if (server.moving) |tab| {
            server.moving = null;
            if (!window.once) server.moveTab(tab, window);
        }
        if (!window.once and window.tabs.items.len == 0 and server.pending_sessions.len > 0) server.tabsOf(window, server.pending_sessions);
        server.pending_sessions = "";
        if (window.tabs.items.len == 0) {
            server.newTab(window, hostname, null) catch |err| {
                log.err("failed to open the first tab: {}", .{err});
            };
        }
        server.arrange(window);
    }

    /// A tab in WINDOW for each of the sessions of this machine named in
    /// NAMES, in that order, after the tab shown; the first of them is the
    /// one shown then.
    fn tabsOf(server: *Server, window: *Window, names: []const u8) void {
        const first = if (window.tabs.items.len == 0) 0 else window.cur + 1;
        var it = std.mem.tokenizeScalar(u8, names, ' ');
        while (it.next()) |name| {
            if (server.isShown(hostname, name)) continue;
            server.newTab(window, hostname, name) catch |err| log.err("failed to open a tab: {}", .{err});
        }
        if (first < window.tabs.items.len) window.cur = first;
    }

    // ------------------------------------------------------------ foot

    /// One foot process serves every pane; panes are footclient windows.
    fn startFoot(server: *Server, display: []const u8) !void {
        const runtime = getenv("XDG_RUNTIME_DIR") orelse "/tmp";
        server.foot_socket = try std.fmt.allocPrintSentinel(
            gpa,
            "{s}/teleportty-foot-{s}.sock",
            .{ runtime, display },
            0,
        );
        _ = std.c.unlink(server.foot_socket);
        var arg: [300]u8 = undefined;
        const s = try std.fmt.bufPrint(&arg, "--server={s}", .{server.foot_socket});
        spawn(&.{ "foot", s, "--log-level=error" });

        const loop = server.wl_server.getEventLoop();
        server.foot_timer = try loop.addTimer(*Server, footPoll, server);
        try server.foot_timer.?.timerUpdate(10);
    }

    fn footPoll(server: *Server) c_int {
        if (std.c.access(server.foot_socket, 0) == 0) {
            server.foot_ready = true;
            for (server.windows.items) |window| {
                for (window.tabs.items) |tab| server.spawnPending(tab.root);
            }
            if (!server.list_wait) if (server.listingWindow()) |w| server.showList(w);
            return 0;
        }
        server.foot_waited_ms += 10;
        if (server.foot_waited_ms > 10_000) {
            log.err("foot --server did not come up; is foot installed?", .{});
            server.wl_server.terminate();
            return 0;
        }
        server.foot_timer.?.timerUpdate(10) catch {};
        return 0;
    }

    fn spawnPending(server: *Server, node: ?*Node) void {
        const n = node orelse return;
        switch (n.kind) {
            .leaf => |pane| server.spawnTerminal(pane),
            .split => |s| {
                server.spawnPending(s.a);
                server.spawnPending(s.b);
            },
        }
    }

    fn spawnTerminal(server: *Server, pane: *Pane) void {
        if (pane.spawned or !server.foot_ready) return;
        pane.spawned = true;

        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var argv: std.ArrayList([]const u8) = .empty;
        var title_buf: [256]u8 = undefined;

        argv.appendSlice(a, &.{ "footclient", "-s", server.foot_socket, "-a", pane.app_id, "-T", pane.label(&title_buf) }) catch return;
        footOptions(a, &argv) catch return;

        {
            // It starts by way of this same program (tty.zig), which gives
            // it the desktop's display instead of ours and, with the relay,
            // swaps the terminal under it so that its output passes through us.
            if (server.relay) {
                pane.id = server.next_pane_id;
                server.next_pane_id +%= 1;
            }
            argv.appendSlice(a, &.{ self_exe, "pane", std.fmt.allocPrint(a, "{d}", .{pane.id}) catch return }) catch return;
        }
        if (pane.once) {
            // The program itself, with nothing between it and the terminal:
            // it ends when the terminal goes.
            if (pane.isLocal()) {
                if (cfg.command.items.len > 0) {
                    argv.appendSlice(a, cfg.command.items) catch return;
                } else {
                    argv.append(a, once_shell) catch return;
                }
            } else {
                argv.appendSlice(a, &.{ "sh", "-c", once_remote_script, "teleportty", pane.host, pane.label(&title_buf), if (cfg.ssh_keepalive) "k" else "-" }) catch return;
                argv.appendSlice(a, cfg.command.items) catch return;
            }
        } else if (pane.isLocal()) {
            // ([session] attach is a shell command line; the words of
            // [terminal] command follow it as they are, whatever is in them)
            const attach = sessionCommand(a, cfg.session_attach, pane.session) orelse return;
            argv.appendSlice(a, &.{ "sh", "-c", std.fmt.allocPrint(a, "exec {s} \"$@\"", .{attach}) catch return, "teleportty-wl" }) catch return;
            // Only a session made here starts with the configured command;
            // one that exists already runs whatever it runs.
            if (pane.fresh) argv.appendSlice(a, cfg.command.items) catch return;
        } else {
            // (k: keep-alive options for ssh; r: connect again by itself)
            const opts: []const u8 = if (cfg.ssh_keepalive and cfg.ssh_reconnect) "kr" else if (cfg.ssh_keepalive) "k" else if (cfg.ssh_reconnect) "r" else "-";
            argv.appendSlice(a, &.{ "sh", "-c", remote_script, "teleportty", pane.host, pane.session, pane.label(&title_buf), opts, reconnectStamp(a), sessionCommand(a, cfg.session_attach, pane.session) orelse return }) catch return;
            // (the words after the label: what a session made here starts with)
            if (pane.fresh) argv.appendSlice(a, cfg.command.items) catch return;
        }
        spawn(argv.items);
    }

    /// The file whose change tells the waiting connections to try now.
    fn reconnectStamp(a: std.mem.Allocator) []const u8 {
        return std.fmt.allocPrint(a, "{s}.reconnect", .{ipcPath()}) catch "/dev/null";
    }

    /// Every pane on another machine that waits to connect again tries now.
    fn reconnectNow(_: *Server) void {
        var buf: [600]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&buf);
        const path = fba.allocator().dupeSentinel(u8, reconnectStamp(fba.allocator()), 0) catch return;
        const fd = std.c.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, @as(std.c.mode_t, 0o600));
        if (fd < 0) return;
        defer _ = std.c.close(fd);
        var num: [32]u8 = undefined;
        const text_ = std.fmt.bufPrint(&num, "{d}\n", .{nowMs()}) catch return;
        _ = std.c.write(fd, text_.ptr, text_.len);
    }

    /// What foot is told on top of its own file (foot.ini), which is
    /// otherwise left alone: fonts, colours and alpha are written there.
    fn footOptions(a: std.mem.Allocator, argv: *std.ArrayList([]const u8)) !void {
        // The bell of a terminal nobody is looking at reaches us as a request
        // for attention.
        try argv.appendSlice(a, &.{ "-o", "bell.urgent=yes" });
    }

    // ------------------------------------------------------------ panes, tabs

    /// A machine as ssh is told it: a name of its configuration, or
    /// user@host. (The same rule as the earlier teleportty's.)
    fn hostOk(s: []const u8) bool {
        if (s.len == 0 or s.len > 64 or s[0] == '-') return false;
        for (s) |c| {
            if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "-_.@:[]%", c) == null) return false;
        }
        return true;
    }

    /// The workspace's machines (its shared list; the names only: how to
    /// reach one is each device's own, in its ssh configuration).
    fn machines(server: *Server, a: std.mem.Allocator) []const []const u8 {
        var list: std.ArrayList([]const u8) = .empty;
        if (server.ws.hosts.len == 0) return &.{};
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, server.ws.hosts, .{}) catch return &.{};
        if (parsed != .array) return &.{};
        for (parsed.array.items) |v| {
            if (v == .string and hostOk(v.string)) list.append(a, v.string) catch {};
        }
        return list.items;
    }

    fn machineHas(server: *Server, host: []const u8) bool {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        for (server.machines(arena.allocator())) |h| if (std.mem.eql(u8, h, host)) return true;
        return false;
    }

    /// Put HOST on the workspace's list of machines, or take it off.
    fn machineSet(server: *Server, host: []const u8, on: bool) void {
        if (!hostOk(host) or server.machineHas(host) == on) return;
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        var text_list: std.ArrayList(u8) = .empty;
        defer text_list.deinit(gpa);
        text_list.append(gpa, '[') catch return;
        var first = true;
        for (server.machines(arena.allocator())) |h| {
            if (!on and std.mem.eql(u8, h, host)) continue;
            text_list.print(gpa, "{s}\"{s}\"", .{ if (first) "" else ",", h }) catch return;
            first = false;
        }
        if (on) text_list.print(gpa, "{s}\"{s}\"", .{ if (first) "" else ",", host }) catch return;
        text_list.append(gpa, ']') catch return;
        const new = gpa.dupe(u8, text_list.items) catch return;
        if (server.ws.hosts.len > 0) gpa.free(server.ws.hosts);
        server.ws.hosts = new;
        server.saveNow();
        server.syncSoon();
    }

    fn validName(s: []const u8) bool {
        if (s.len == 0 or s.len > 64 or s[0] == '-') return false;
        for (s) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
        }
        return true;
    }

    fn collect(node: ?*Node, list: *std.ArrayList(*Pane)) void {
        const n = node orelse return;
        switch (n.kind) {
            .leaf => |pane| list.append(gpa, pane) catch {},
            .split => |s| {
                collect(s.a, list);
                collect(s.b, list);
            },
        }
    }

    fn allPanes(server: *Server, list: *std.ArrayList(*Pane)) void {
        for (server.windows.items) |window| {
            for (window.tabs.items) |tab| collect(tab.root, list);
        }
    }

    /// `PREFIX-N` that neither zmx on this machine nor an open pane uses.
    fn newSessionName(server: *Server) ![]const u8 {
        var taken: std.ArrayList([]const u8) = .empty;
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();

        var list_buf: [600]u8 = undefined;
        const list_cmd = std.fmt.bufPrintSentinel(&list_buf, "{s} 2>/dev/null", .{if (cfg.session_list.len > 0) cfg.session_list else "true"}, 0) catch "true";
        if (popen(list_cmd, "r")) |f| {
            var line: [256]u8 = undefined;
            while (fgets(&line, line.len, f)) |p| {
                const s = std.mem.trim(u8, std.mem.span(@as([*:0]u8, @ptrCast(p))), " \t\r\n");
                if (s.len > 0) try taken.append(a, try a.dupe(u8, s));
            }
            _ = pclose(f);
        }
        var panes: std.ArrayList(*Pane) = .empty;
        defer panes.deinit(gpa);
        server.allPanes(&panes);
        for (panes.items) |p| {
            if (p.isLocal()) try taken.append(a, p.session);
        }

        var n: u32 = 1;
        while (true) : (n += 1) {
            var buf: [96]u8 = undefined;
            const name = try std.fmt.bufPrint(&buf, "{s}-{d}", .{ server.prefix, n });
            for (taken.items) |t| {
                if (std.mem.eql(u8, t, name)) break;
            } else return gpa.dupe(u8, name);
        }
    }

    fn createPane(server: *Server, tab: *Tab, host: []const u8, session: ?[]const u8) !*Pane {
        const once = tab.window.once;
        // (a one-time window holds no session, and no other window a one-time terminal)
        if (once and session != null) return error.OneTimeWindow;
        const name = if (session) |s| try gpa.dupe(u8, s) else if (once) try std.fmt.allocPrint(gpa, "~{d}", .{server.next_once}) else try server.newSessionName();
        errdefer gpa.free(name);
        if (once) server.next_once +%= 1;
        const pane = try gpa.create(Pane);
        errdefer gpa.destroy(pane);
        const node = try gpa.create(Node);
        errdefer gpa.destroy(node);
        const tree = try tab.tree.createSceneTree();
        errdefer tree.node.destroy();

        pane.* = .{
            .tab = tab,
            .node = node,
            .host = try gpa.dupe(u8, host),
            .session = name,
            .app_id = try std.fmt.allocPrintSentinel(gpa, "teleportty/{s}/{s}", .{ host, name }, 0),
            .tree = tree,
            .label_buf = try tree.createSceneBuffer(null),
            .dim = try tree.createSceneRect(0, 0, &look.dim),
            .fresh = session == null,
            .once = once,
        };
        pane.edge_r = try tree.createSceneRect(gap, 0, &look.divider.floats(1));
        pane.edge_b = try tree.createSceneRect(0, gap, &look.divider.floats(1));
        node.* = .{ .kind = .{ .leaf = pane } };
        return pane;
    }

    fn newTab(server: *Server, window: *Window, host: []const u8, session: ?[]const u8) !void {
        if (window.listing) server.claim(window, "");
        const tab = try gpa.create(Tab);
        errdefer gpa.destroy(tab);
        tab.* = .{ .window = window, .tree = try window.tree.createSceneTree() };
        errdefer tab.tree.node.destroy();

        const pane = try server.createPane(tab, host, session);
        tab.root = pane.node;
        tab.focus = pane;

        const at = if (window.tabs.items.len == 0) 0 else window.cur + 1;
        try window.tabs.insert(gpa, at, tab);
        window.cur = at;
        server.spawnTerminal(pane);
    }

    /// Put a new pane beside TARGET, in the same tab and on the same host.
    fn splitPane(server: *Server, target: *Pane, dir: Dir, host: []const u8, session: ?[]const u8) !*Pane {
        const tab = target.tab;
        const pane = try server.createPane(tab, host, session);
        const split = try gpa.create(Node);

        const old = target.node;
        split.* = .{
            .parent = old.parent,
            .kind = .{ .split = .{ .dir = dir, .ratio = 0.5, .a = old, .b = pane.node } },
        };
        if (old.parent) |p| {
            if (p.kind.split.a == old) p.kind.split.a = split else p.kind.split.b = split;
        } else {
            tab.root = split;
        }
        old.parent = split;
        pane.node.parent = split;

        tab.focus = pane;
        tab.zoom = false;
        server.spawnTerminal(pane);
        return pane;
    }

    fn firstLeaf(node: *Node) *Pane {
        var n = node;
        while (true) switch (n.kind) {
            .leaf => |pane| return pane,
            .split => |s| n = s.a,
        };
    }

    /// The pane's window is gone (the session ended or was closed).
    fn removePane(server: *Server, pane: *Pane) void {
        server.drag = null;
        const tab = pane.tab;
        const window = tab.window;
        const node = pane.node;

        if (node.parent) |p| {
            const sibling = if (p.kind.split.a == node) p.kind.split.b else p.kind.split.a;
            sibling.parent = p.parent;
            if (p.parent) |gp| {
                if (gp.kind.split.a == p) gp.kind.split.a = sibling else gp.kind.split.b = sibling;
            } else {
                tab.root = sibling;
            }
            if (tab.focus == pane) tab.focus = firstLeaf(sibling);
            gpa.destroy(p);
        } else {
            tab.root = null;
            tab.focus = null;
        }
        tab.zoom = false;

        if (pane.toplevel) |t| {
            t.pane = null;
            t.scene_tree.node.setEnabled(false);
            t.scene_tree.node.reparent(&server.scene.tree);
        }
        pane.tree.node.destroy();
        gpa.free(pane.host);
        gpa.free(pane.session);
        gpa.free(pane.app_id);
        gpa.destroy(node);
        gpa.destroy(pane);

        const gone = tab.root == null and server.removeTab(tab);
        if (!gone) server.arrange(window);
    }

    fn freeNode(server: *Server, node: *Node, close: bool) void {
        switch (node.kind) {
            .leaf => |pane| {
                if (pane.toplevel) |t| {
                    t.pane = null;
                    t.scene_tree.node.setEnabled(false);
                    t.scene_tree.node.reparent(&server.scene.tree);
                    // Closing the terminal window detaches from the session.
                    if (close) t.xdg_toplevel.sendClose();
                }
                gpa.free(pane.host);
                gpa.free(pane.session);
                gpa.free(pane.app_id);
                gpa.destroy(pane);
            },
            .split => |s| {
                server.freeNode(s.a, close);
                server.freeNode(s.b, close);
            },
        }
        gpa.destroy(node);
    }

    /// The window's output is going away: its close button, or its last
    /// session ended. The window goes; a window that still has sessions is
    /// remembered and comes back at the next start.
    fn windowGone(server: *Server, window: *Window) void {
        if (server.chooser) |c| {
            if (c.window == window) server.chooser = null;
        }
        if (server.palette) |p| if (p.window == window) {
            // (its tree goes with the window's)
            server.palette = null;
            if (p.toplevel) |t| server.dismiss(t);
        };
        server.drag = null;
        if (server.host_scale) |hs| {
            if (window.wlr_output.isWl()) hostscale.forget(hs, window.wlr_output.wlGetSurface());
        }
        if (window.host) |h| h.destroy();
        window.host = null;
        window.frame.link.remove();
        window.request_state.link.remove();
        window.destroy.link.remove();
        if (server.leaving) return;
        // (a window without sessions does not come back)
        if (window.place) |p| if (server.host_scale) |hs| hostscale.placeDrop(hs, p, window.listing or window.once or window.tabs.items.len == 0);
        window.place = null;

        // Its last session ended: it leaves the workspace, everywhere.
        if (window.tabs.items.len == 0 and !window.dropped) server.noteDeleted(window.id());

        const last = server.windows.items.len <= 1;
        if (last) {
            // Nothing left on screen: leave. The sessions stay in zmx.
            server.viewedNow();
            server.saveNow();
            server.leaving = true;
            server.wl_server.terminate();
            return;
        }

        // The output is still being taken apart around us: nothing may become
        // visible on it now. Hide first, move the other windows afterwards.
        window.tree.node.setEnabled(false);

        if (window.tabs.items.len > 0 and !window.dropped) {
            if (gpa.create(Out)) |out| {
                defer gpa.destroy(out);
                out.* = .{};
                saveWindow(window, out, false);
                if (!out.overflow) {
                    if (gpa.dupe(u8, out.buf[0..out.len])) |copy| {
                        server.detached.append(gpa, copy) catch gpa.free(copy);
                    } else |_| {}
                }
            } else |_| {}
        }
        for (window.tabs.items) |tab| {
            if (tab.root) |root| server.freeNode(root, true);
            gpa.destroy(tab);
        }
        window.tabs.deinit(gpa);
        window.marks.deinit(gpa);
        // (its callout goes with its tree)
        if (window.server.callout) |c| if (c.window == window) {
            window.server.callout = null;
        };
        window.tree.node.destroy();
        if (std.mem.indexOfScalar(*Window, server.windows.items, window)) |i| {
            _ = server.windows.orderedRemove(i);
        }
        if (server.current == window) server.current = server.windows.items[0];
        gpa.destroy(window);

        const loop = server.wl_server.getEventLoop();
        _ = loop.addIdle(*Server, arrangeAll, server) catch {};
    }

    fn arrangeAll(server: *Server) void {
        if (server.leaving) return;
        for (server.windows.items) |w| server.arrange(w);
    }

    /// True if the window went with its last tab.
    /// Take TAB, with its terminals as they are, to the window TO. A window
    /// that is left empty goes, as one whose last session ended.
    fn moveTab(server: *Server, tab: *Tab, to: *Window) void {
        const from = tab.window;
        if (from == to) return;
        const idx = std.mem.indexOfScalar(*Tab, from.tabs.items, tab) orelse return;
        to.tabs.append(gpa, tab) catch return;
        _ = from.tabs.orderedRemove(idx);
        tab.window = to;
        tab.tree.node.reparent(to.tree);
        to.cur = to.tabs.items.len - 1;
        to.bar.node.raiseToTop();
        server.drag = null;
        server.closePalette();
        if (to.wlr_output.isWl()) if (server.host_scale) |hs| hostscale.attention(hs, to.wlr_output.wlGetSurface());
        server.current = to;
        server.arrange(to);
        if (from.tabs.items.len == 0) {
            from.wlr_output.destroy();
        } else {
            if (from.cur > idx or from.cur >= from.tabs.items.len) from.cur -= 1;
            server.arrange(from);
        }
    }

    fn removeTab(server: *Server, tab: *Tab) bool {
        if (server.moving == tab) server.moving = null;
        const window = tab.window;
        const idx = std.mem.indexOfScalar(*Tab, window.tabs.items, tab) orelse return false;
        _ = window.tabs.orderedRemove(idx);
        tab.tree.node.destroy();
        gpa.destroy(tab);

        if (window.tabs.items.len == 0) {
            // Last session ended: the window has nothing left to show.
            window.wlr_output.destroy();
            return true;
        }
        if (window.cur > idx or window.cur >= window.tabs.items.len) window.cur -= 1;
        return false;
    }

    fn windowAt(server: *Server, lx: f64, ly: f64) ?*Window {
        for (server.windows.items) |w| {
            if (lx >= @as(f64, @floatFromInt(w.x)) and lx < @as(f64, @floatFromInt(w.x + w.width)) and
                ly >= @as(f64, @floatFromInt(w.y)) and ly < @as(f64, @floatFromInt(w.y + w.height))) return w;
        }
        return null;
    }

    /// End every session of the tab. The panes go as their windows close.
    fn closeTab(server: *Server, tab: *Tab) void {
        _ = server;
        var panes: std.ArrayList(*Pane) = .empty;
        defer panes.deinit(gpa);
        collect(tab.root, &panes);
        for (panes.items) |pane| {
            // (a one-time terminal has no session: its program goes with it)
            if (!pane.once) endSession(pane.host, pane.session);
            if (pane.toplevel) |t| t.xdg_toplevel.sendClose();
        }
    }

    fn endSession(host: []const u8, session: []const u8) void {
        if (!hostOk(host) or !validName(session)) return;
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        if (cfg.session_kill.len == 0) return;
        const kill = sessionCommand(arena.allocator(), cfg.session_kill, session) orelse return;
        if (isLocalHost(host)) {
            spawn(&.{ "sh", "-c", kill });
        } else {
            var buf: [900]u8 = undefined;
            const script = std.fmt.bufPrint(
                &buf,
                "PATH=\"$HOME/.local/bin:$HOME/bin:$PATH\"; {s}",
                .{kill},
            ) catch return;
            spawn(&.{ "ssh", "-o", "BatchMode=yes", "--", host, script });
        }
    }

    /// End every session of a saved layout (a tab's, as it is in a record).
    fn endSessionsOf(v: std.json.Value) void {
        if (v != .object) return;
        if (v.object.get("pane")) |p| {
            if (p != .object) return;
            const host = p.object.get("host") orelse return;
            const session = p.object.get("session") orelse return;
            if (host == .string and session == .string) endSession(host.string, session.string);
            return;
        }
        const c = v.object.get("children") orelse return;
        if (c != .array) return;
        for (c.array.items) |child| endSessionsOf(child);
    }

    fn paneAt(server: *Server, lx: f64, ly: f64) ?*Pane {
        const window = server.windowAt(lx, ly) orelse return null;
        const tab = window.currentTab() orelse return null;
        const x = lx - @as(f64, @floatFromInt(window.x));
        const y = ly - @as(f64, @floatFromInt(window.y));
        var panes: std.ArrayList(*Pane) = .empty;
        defer panes.deinit(gpa);
        collect(tab.root, &panes);
        for (panes.items) |pane| {
            if (tab.zoom and pane != tab.focus) continue;
            const b = pane.box;
            if (x >= @as(f64, @floatFromInt(b.x)) and x < @as(f64, @floatFromInt(b.x + b.width)) and
                y >= @as(f64, @floatFromInt(b.y)) and y < @as(f64, @floatFromInt(b.y + b.height)))
                return pane;
        }
        return null;
    }

    fn neighbour(tab: *Tab, from: *Pane, side: Side) ?*Pane {
        var panes: std.ArrayList(*Pane) = .empty;
        defer panes.deinit(gpa);
        collect(tab.root, &panes);

        const f = from.box;
        const fcx = f.x + @divTrunc(f.width, 2);
        const fcy = f.y + @divTrunc(f.height, 2);
        var best: ?*Pane = null;
        var best_score: i64 = std.math.maxInt(i64);
        for (panes.items) |p| {
            if (p == from) continue;
            const b = p.box;
            const dist: i64, const overlaps: bool, const off: i64 = switch (side) {
                .left => .{ f.x - (b.x + b.width), b.y < f.y + f.height and f.y < b.y + b.height, @abs(b.y + @divTrunc(b.height, 2) - fcy) },
                .right => .{ b.x - (f.x + f.width), b.y < f.y + f.height and f.y < b.y + b.height, @abs(b.y + @divTrunc(b.height, 2) - fcy) },
                .up => .{ f.y - (b.y + b.height), b.x < f.x + f.width and f.x < b.x + b.width, @abs(b.x + @divTrunc(b.width, 2) - fcx) },
                .down => .{ b.y - (f.y + f.height), b.x < f.x + f.width and f.x < b.x + b.width, @abs(b.x + @divTrunc(b.width, 2) - fcx) },
            };
            if (dist < 0 or !overlaps) continue;
            const score = dist * 100_000 + off;
            if (score < best_score) {
                best_score = score;
                best = p;
            }
        }
        return best;
    }

    // ------------------------------------------------------------ layout

    /// The two halves of BOX a split divides it into.
    fn halves(dir: Dir, ratio: f32, box: wlr.Box) [2]wlr.Box {
        var a = box;
        var b = box;
        switch (dir) {
            .right => {
                a.width = @max(1, @as(i32, @intFromFloat(@as(f32, @floatFromInt(box.width - gap)) * ratio)));
                b.x = box.x + a.width + gap;
                b.width = @max(1, box.width - a.width - gap);
            },
            .down => {
                a.height = @max(1, @as(i32, @intFromFloat(@as(f32, @floatFromInt(box.height - gap)) * ratio)));
                b.y = box.y + a.height + gap;
                b.height = @max(1, box.height - a.height - gap);
            },
        }
        return .{ a, b };
    }

    fn layout(server: *Server, node: *Node, box: wlr.Box) void {
        switch (node.kind) {
            .leaf => |pane| server.placePane(pane, box),
            .split => |s| {
                const h = halves(s.dir, s.ratio, box);
                server.layout(s.a, h[0]);
                server.layout(s.b, h[1]);
            },
        }
    }

    const grab_reach = 4;

    /// The divider within reach of X, Y (in the window), if any.
    fn dividerAt(node: *Node, box: wlr.Box, x: f64, y: f64) ?Drag {
        const s = switch (node.kind) {
            .leaf => return null,
            .split => |s| s,
        };
        const h = halves(s.dir, s.ratio, box);
        const inside = x >= @as(f64, @floatFromInt(box.x)) and x < @as(f64, @floatFromInt(box.x + box.width)) and
            y >= @as(f64, @floatFromInt(box.y)) and y < @as(f64, @floatFromInt(box.y + box.height));
        if (!inside) return null;
        const edge: f64 = @floatFromInt(if (s.dir == .right) h[1].x else h[1].y);
        const at = if (s.dir == .right) x else y;
        if (at >= edge - gap - grab_reach and at < edge + grab_reach) return .{ .node = node, .box = box, .window = undefined };
        return dividerAt(s.a, h[0], x, y) orelse dividerAt(s.b, h[1], x, y);
    }

    fn dividerUnderCursor(server: *Server) ?Drag {
        const window = server.windowAt(server.cursor.x, server.cursor.y) orelse return null;
        const tab = window.currentTab() orelse return null;
        if (tab.zoom) return null;
        const root = tab.root orelse return null;
        const x = server.cursor.x - @as(f64, @floatFromInt(window.x));
        const y = server.cursor.y - @as(f64, @floatFromInt(window.y));
        var d = dividerAt(root, window.content, x, y) orelse return null;
        d.window = window;
        return d;
    }

    fn dragTo(server: *Server, d: Drag) void {
        const s = &d.node.kind.split;
        const pos = if (s.dir == .right)
            server.cursor.x - @as(f64, @floatFromInt(d.window.x + d.box.x))
        else
            server.cursor.y - @as(f64, @floatFromInt(d.window.y + d.box.y));
        const span: f64 = @floatFromInt(@max(1, (if (s.dir == .right) d.box.width else d.box.height) - gap));
        const ratio: f32 = @floatCast(std.math.clamp(pos / span, 0.05, 0.95));
        if (ratio == s.ratio) return;
        s.ratio = ratio;
        server.arrange(d.window);
    }

    fn placePane(server: *Server, pane: *Pane, box: wlr.Box) void {
        pane.box = box;
        const lh: i32 = if (box.height > 3 * label_height) pane.tab.label_h else 0;
        pane.tree.node.setPosition(box.x, box.y);
        pane.dim.setSize(box.width, box.height);
        if (pane.edge_r) |e| {
            e.setSize(gap, box.height);
            e.node.setPosition(box.width, 0);
        }
        if (pane.edge_b) |e| {
            e.setSize(box.width + gap, gap);
            e.node.setPosition(0, box.height);
        }
        if (pane.toplevel) |t| {
            if (!t.overlay) t.scene_tree.node.setPosition(0, lh);
            t.resize(box.width, box.height - lh);
        }
        pane.label_buf.node.setEnabled(lh > 0);
        if (lh > 0) server.drawLabel(pane);
    }

    /// The pane's line: where it is, and what its program says of itself.
    fn drawLabel(server: *Server, pane: *Pane) void {
        const lh = pane.tab.label_h;
        if (lh == 0 or pane.box.width < 8 or !pane.label_buf.node.enabled) return;
        server.loadFont();
        const font = server.font orelse return;
        const scale = server.scale;
        const px = struct {
            fn f(v: i32, s: f32) i32 {
                return @intFromFloat(@round(@as(f32, @floatFromInt(v)) * s));
            }
        }.f;
        const w = px(pane.box.width, scale);
        const h = px(lh, scale);
        const canvas = text.Canvas.create(w, h) catch return;
        defer canvas.drop();
        canvas.fill(0, 0, w, h, look.bar);
        const focused = pane.tab.focus == pane;
        const pad = px(8, scale);
        var name_buf: [160]u8 = undefined;
        var pen = canvas.text(font, pane.label(&name_buf), pad, 0, h, w - pad, if (focused) look.fg else look.fg_dim);
        var word_buf: [32]u8 = undefined;
        const st = &pane.status;
        const word = st.word(&word_buf);
        if (word.len > 0) {
            pen += px(10, scale);
            const colour = if (st.away) look.fg_dim else switch (st.state) {
                .blocked, .paused => look.bell,
                .failed => look.failed,
                .done => look.done,
                else => look.fg_dim,
            };
            pen = canvas.text(font, word, pen, 0, h, w - pad, colour);
            if (st.msg_len > 0 and !st.away) {
                pen += px(8, scale);
                _ = canvas.text(font, st.text(), pen, 0, h, w - pad, look.fg_dim);
            }
        }
        pane.label_buf.setBuffer(&canvas.base);
        pane.label_buf.setDestSize(pane.box.width, lh);
        pane.label_buf.node.setPosition(0, 0);
    }

    /// Recompute positions, visibility and the tab bar, then the focus.
    fn arrange(server: *Server, window: *Window) void {
        var w: c_int = 0;
        var h: c_int = 0;
        window.wlr_output.effectiveResolution(&w, &h);
        if (window.next_w > 0) {
            w = window.next_w;
            h = window.next_h;
        } else if (window.host != null and window.logical_w > 0) {
            // Exactly what the desktop asked for, not the rounded pixel size.
            w = window.logical_w;
            h = window.logical_h;
        }
        window.width = w;
        window.height = h;
        window.bg.setSize(w, h);
        window.bg.node.setEnabled(window.listing);
        // (where it stands in the space the windows share)
        var where: wlr.Box = undefined;
        server.output_layout.getBox(window.wlr_output, &where);
        window.x = where.x;
        window.y = where.y;
        window.tree.node.setPosition(window.x, window.y);

        const content: wlr.Box = .{
            .x = 0,
            .y = bar_height,
            .width = w,
            .height = @max(1, h - bar_height),
        };
        window.content = content;

        for (window.tabs.items, 0..) |tab, i| {
            tab.tree.node.setEnabled(i == window.cur);
            const root = tab.root orelse continue;
            var panes: std.ArrayList(*Pane) = .empty;
            defer panes.deinit(gpa);
            collect(root, &panes);
            // A pane alone has its name on the tab; several have a line each.
            tab.label_h = if (panes.items.len > 1) label_height else 0;
            server.layout(root, content);

            for (panes.items) |pane| {
                const focused = pane == tab.focus;
                if (tab.zoom) {
                    pane.tree.node.setEnabled(focused);
                    if (focused) server.placePane(pane, content);
                } else {
                    pane.tree.node.setEnabled(true);
                }
                pane.dim.node.setEnabled(!focused and panes.items.len > 1);
                pane.dim.node.raiseToTop();
            }
        }

        server.drawBar(window);
        server.placePalette();
        server.syncFocus();
        if (server.save_timer) |t| t.timerUpdate(300) catch {};
        server.syncSoon();
    }

    /// A box with round corners, W x H, in pixels from its corner.
    const Round = struct {
        w: f32,
        h: f32,
        radius: f32,
        /// How far inside the outline.
        inset: f32 = 0,

        fn in(b: Round, x: f32, y: f32) bool {
            const r = @max(0, b.radius - b.inset);
            const qx = @abs(x - b.w / 2) - (b.w / 2 - b.inset - r);
            const qy = @abs(y - b.h / 2) - (b.h / 2 - b.inset - r);
            const ox = @max(qx, 0);
            const oy = @max(qy, 0);
            return @sqrt(ox * ox + oy * oy) + @min(@max(qx, qy), 0) <= r;
        }

        /// The box at X, Y in the colour FACE, its outline LINE thick in EDGE.
        fn draw(canvas: *text.Canvas, x: i32, y: i32, w: i32, h: i32, radius: i32, line: i32, edge: Rgb, face: Rgb) void {
            var b: Round = .{ .w = @floatFromInt(w), .h = @floatFromInt(h), .radius = @floatFromInt(radius) };
            canvas.paint(x, y, w, h, edge, b, Round.in);
            b.inset = @floatFromInt(line);
            canvas.paint(x, y, w, h, face, b, Round.in);
        }
    };

    /// The palette's button at the right end of WINDOW's bar: a magnifying
    /// glass (the palette is searched by typing) and, in the same box, the
    /// key that opens it, each key of it as a key cap, so that the key is
    /// learnt. The keys are left out where the box would begin left of ROOM.
    /// Returns where the box begins.
    fn drawButton(server: *Server, window: *Window, canvas: *text.Canvas, bh: i32, room: i32) i32 {
        const scale = server.scale;
        const px = struct {
            fn px(v: i32, s: f32) i32 {
                return @intFromFloat(@round(@as(f32, @floatFromInt(v)) * s));
            }
        }.px;
        const bw = px(window.width, scale);
        const open = if (server.palette) |p| p.window == window else false;
        const lit = open or server.hover_button == window;
        const face = mix(window.barColour(), look.fg, if (open) 0.12 else if (lit) 0.08 else 0.04);
        const edge = mix(window.barColour(), look.fg, if (lit) 0.2 else 0.13);
        const ink = if (lit) look.fg else window.dimColour();
        const line = @max(1, px(1, scale));
        const h = px(20, scale);
        const y = @divTrunc(bh - h, 2);
        const end = bw - px(7, scale);

        // The glass goes by the bar's letters, as the marks of the tabs do.
        var d = px(12, scale);
        var top = @divTrunc(bh - d, 2);
        if (server.font) |font| {
            const m = markSize(font);
            d = m.d;
            top = font.baseline(0, bh) - m.cap - @divTrunc(m.d - m.cap, 2);
        }

        // The key, its parts apart ("Ctrl", "⇧", "P").
        const max_caps = 5;
        var caps: [max_caps][]const u8 = undefined;
        var widths: [max_caps]i32 = undefined;
        var n: usize = 0;
        var key_buf: [64]u8 = undefined;
        const cap_pad = px(4, scale);
        const cap_gap = px(3, scale);
        var caps_w: i32 = 0;
        if (server.loadKeyFont()) |kf| {
            var key: []const u8 = "";
            for (bindings.items) |b| {
                if (b.action == .palette) {
                    key = keyText(&key_buf, b);
                    break;
                }
            }
            var it = std.mem.splitScalar(u8, key, '+');
            while (it.next()) |part| {
                if (part.len == 0) continue;
                if (n == max_caps) {
                    n = 0;
                    break;
                }
                caps[n] = if (std.mem.eql(u8, part, "Shift")) "⇧" else part;
                widths[n] = @max(px(8, scale), kf.measure(caps[n], bw).width) + 2 * cap_pad;
                caps_w += widths[n] + (if (n > 0) cap_gap else 0);
                n += 1;
            }
            if (n == 0) caps_w = 0;
        }

        const lone = px(6, scale) + d + px(6, scale);
        const full = px(8, scale) + d + px(6, scale) + caps_w + px(4, scale);
        const keyed = n > 0 and end - full >= room;
        const w = if (keyed) full else lone;
        const x = end - w;
        window.button_x0 = x;
        Round.draw(canvas, x, y, w, h, px(5, scale), line, edge, face);
        canvas.shape(x + (if (keyed) px(8, scale) else px(6, scale)), top, d, ink, shapes.glass);
        if (keyed) {
            const kf = server.key_font.?;
            const ch = px(16, scale);
            const cy = @divTrunc(bh - ch, 2);
            var cx = x + px(8, scale) + d + px(6, scale);
            for (caps[0..n], widths[0..n]) |cap, cw| {
                Round.draw(canvas, cx, cy, cw, ch, px(3, scale), line, mix(window.barColour(), look.fg, if (lit) 0.35 else 0.2), mix(window.barColour(), look.fg, if (lit) 0.14 else 0.07));
                const tw = kf.measure(cap, bw).width;
                _ = canvas.text(kf, cap, cx + @divTrunc(cw - tw, 2), cy, ch, cx + cw, if (lit) look.fg else mix(window.dimColour(), look.fg, 0.35));
                cx += cw + cap_gap;
            }
        }
        return x;
    }

    /// The font of the key caps: the bar's, four fifths as large.
    fn loadKeyFont(server: *Server) ?text.Font {
        if (server.key_font) |f| return f;
        var buf: [256]u8 = undefined;
        var size: f32 = (cfg.ui_font_size orelse 13.0) * 0.75;
        var family: []const u8 = cfg.ui_font_family orelse "sans";
        if (std.c.getenv("TELEPORTTY_FONT")) |f| {
            // "family:size=N": the same family, and its size if it is told.
            const spec = std.mem.span(f);
            const colon = std.mem.indexOfScalar(u8, spec, ':') orelse spec.len;
            family = spec[0..colon];
            if (std.mem.indexOf(u8, spec, "size=")) |at| {
                var e = at + 5;
                while (e < spec.len and (std.ascii.isDigit(spec[e]) or spec[e] == '.')) e += 1;
                size = std.fmt.parseFloat(f32, spec[at + 5 .. e]) catch size;
            }
        }
        const z = std.fmt.bufPrintSentinel(&buf, "{s}:size={d:.2}", .{ family, size * 0.8 }, 0) catch return null;
        server.key_font = text.Font.load(z.ptr, @intFromFloat(@round(96 * server.scale))) catch null;
        return server.key_font;
    }

    /// The pointer has moved: light the palette's button while it is on it.
    fn buttonPointer(server: *Server) void {
        var on: ?*Window = null;
        if (server.windowAt(server.cursor.x, server.cursor.y)) |window| {
            const x = server.cursor.x - @as(f64, @floatFromInt(window.x));
            const y = server.cursor.y - @as(f64, @floatFromInt(window.y));
            if (y >= 0 and y < bar_height and x * server.scale >= @as(f64, @floatFromInt(window.button_x0))) on = window;
        }
        if (on == server.hover_button) return;
        const was = server.hover_button;
        server.hover_button = on;
        for (server.windows.items) |w| {
            if (w == was or w == on) server.drawBar(w);
        }
    }

    fn loadFont(server: *Server) void {
        if (server.font != null) return;
        var font_buf: [256]u8 = undefined;
        const name: [*:0]const u8 = if (std.c.getenv("TELEPORTTY_FONT")) |f| f else blk: {
            // Sizes in the settings are CSS pixels: 4 px = 3 pt.
            const pt = (cfg.ui_font_size orelse 13.0) * 0.75;
            const z = std.fmt.bufPrintSentinel(&font_buf, "{s}:size={d:.2}", .{ cfg.ui_font_family orelse "sans", pt }, 0) catch break :blk "sans:size=10";
            break :blk z.ptr;
        };
        server.font = text.Font.load(name, @intFromFloat(@round(96 * server.scale))) catch null;
    }

    fn drawBar(server: *Server, window: *Window) void {
        const scale = server.scale;
        const px = struct {
            fn f(v: i32, s: f32) i32 {
                return @intFromFloat(@round(@as(f32, @floatFromInt(v)) * s));
            }
        }.f;

        server.loadFont();

        const bw = px(window.width, scale);
        const bh = px(bar_height, scale);
        const canvas = text.Canvas.create(bw, bh) catch return;
        defer canvas.drop();
        canvas.fill(0, 0, bw, bh, window.barColour());

        const n: i32 = @intCast(window.tabs.items.len);
        if (n > 0) {
            const tab_w = px(tabWidth(window.width, n), scale);
            const closable = tabWidth(window.width, n) >= tab_close_min;
            const pad = px(12, scale);
            for (window.tabs.items, 0..) |tab, i| {
                const x0 = tab_w * @as(i32, @intCast(i));
                const active = i == window.cur;
                if (active) {
                    canvas.fill(x0, 0, tab_w, bh, window.tabColour());
                    canvas.fill(x0, bh - px(2, scale), tab_w, px(2, scale), look.accent);
                }
                const font = server.font orelse continue;
                if (tab.focus == null) continue;
                var buf: [400]u8 = undefined;
                const name = tab.text(&buf);
                const max_x = x0 + tab_w - (if (closable) px(tab_close, scale) else pad);
                if (closable) {
                    // The "x": two diagonals of small squares.
                    const len = px(8, scale);
                    const t = @max(1, px(1, scale));
                    const cx = x0 + tab_w - px(tab_close, scale) + @divTrunc(px(tab_close, scale) - len, 2);
                    const cy = @divTrunc(bh - len, 2);
                    var k: i32 = 0;
                    while (k + t <= len) : (k += 1) {
                        canvas.fill(cx + k, cy + k, t, t, if (active) look.fg else window.dimColour());
                        canvas.fill(cx + len - t - k, cy + k, t, t, if (active) look.fg else window.dimColour());
                    }
                }
                var start = x0 + pad;
                const mark = tabMark(tab);
                if (mark != tab.mark) {
                    tab.mark = mark;
                    tab.mark_at = nowMs();
                }
                // (the mark itself is a node over the bar: drawMarks)
                if (mark != .none) start += markSize(font).d + markSize(font).gap;
                // A tab on another machine: the machine in a box of its own,
                // which no title a program sets can draw or change.
                const where = tab.machine();
                if (where.len > 0) if (server.loadKeyFont()) |kf| {
                    const tw = kf.measure(where, bw).width;
                    const cw = tw + 2 * px(4, scale);
                    const ch = px(16, scale);
                    if (start + cw <= max_x) {
                        const ground = if (active) window.tabColour() else window.barColour();
                        const cy = @divTrunc(bh - ch, 2);
                        Round.draw(canvas, start, cy, cw, ch, px(3, scale), @max(1, px(1, scale)), mix(ground, look.fg, if (active) 0.35 else 0.2), mix(ground, look.fg, if (active) 0.14 else 0.07));
                        _ = canvas.text(kf, where, start + px(4, scale), cy, ch, start + cw, if (active) look.fg else mix(window.dimColour(), look.fg, 0.35));
                        var plain_buf: [400]u8 = undefined;
                        _ = canvas.text(font, tab.plain(&plain_buf), start + cw + px(6, scale), 0, bh, max_x, if (active) look.fg else window.dimColour());
                        continue;
                    }
                };
                _ = canvas.text(font, name, start, 0, bh, max_x, if (active) look.fg else window.dimColour());
            }
        }

        if (server.font) |font| {
            // The window's name, where the tabs leave room.
            const right = bw - px(bar_button, scale);
            const used = (if (n > 0) px(tabWidth(window.width, n), scale) * n else 0) + px(bar_plus, scale);
            const pad = px(12, scale);
            const m = font.measure(window.name(), bw);
            // A one-time window says so in a box before its name (and
            // without the name, where there is room for the box alone).
            const once_font = if (window.once) server.loadKeyFont() else null;
            const box_w = if (once_font) |kf| kf.measure("once", bw).width + 2 * px(4, scale) else 0;
            const box_gap = if (box_w > 0) px(6, scale) else 0;
            const named = window.name_len > 0 and m.bytes == window.name_len and used + pad + box_w + box_gap + m.width + pad <= right;
            const boxed = box_w > 0 and (named or used + pad + box_w + pad <= right);
            // The palette's button, with its key where the tabs and the
            // window's name leave room for it.
            const name_right = @min(right, server.drawButton(window, canvas, bh, used + pad + (if (named) box_w + box_gap + m.width + pad else if (boxed) box_w + pad else 0)));
            var name_x = name_right;
            if (named) {
                name_x = name_right - pad - m.width;
                _ = canvas.text(font, window.name(), name_x, 0, bh, name_right, window.dimColour());
            }
            if (boxed) {
                const ch = px(16, scale);
                const cy = @divTrunc(bh - ch, 2);
                name_x = (if (named) name_x - box_gap else name_right - pad) - box_w;
                Round.draw(canvas, name_x, cy, box_w, ch, px(3, scale), @max(1, px(1, scale)), mix(look.bar_once, look.fg, 0.4), mix(look.bar_once, look.fg, 0.12));
                _ = canvas.text(once_font.?, "once", name_x + px(4, scale), cy, ch, name_x + box_w, look.fg);
            }
            // A newer release: a click on the note acts on it (the palette
            // has the action too).
            var note_buf: [64]u8 = undefined;
            const note = server.updateNote(&note_buf);
            const nm = font.measure(note, bw);
            window.note_x0 = 0;
            window.note_x1 = 0;
            if (note.len > 0 and nm.bytes == note.len and used + pad + nm.width + pad <= name_x) {
                _ = canvas.text(font, note, name_x - pad - nm.width, 0, bh, name_x, look.accent);
                window.note_x0 = name_x - pad - nm.width - @divTrunc(pad, 2);
                window.note_x1 = name_x - @divTrunc(pad, 2);
            }
        }
        {
            // The "+" after the last tab: a new tab on this machine.
            const x0 = (if (n > 0) px(tabWidth(window.width, n), scale) * n else 0);
            const len = px(10, scale);
            const t = @max(1, px(1, scale));
            const cx = x0 + @divTrunc(px(bar_plus, scale) - len, 2);
            const cy = @divTrunc(bh - len, 2);
            canvas.fill(cx, cy + @divTrunc(len - t, 2), len, t, window.dimColour());
            canvas.fill(cx + @divTrunc(len - t, 2), cy, t, len, window.dimColour());
        }
        if (server.font == null) _ = server.drawButton(window, canvas, bh, bw);

        window.bar.setBuffer(&canvas.base);
        window.bar.setDestSize(window.width, bar_height);
        window.bar.node.setPosition(0, 0);
        server.drawMarks(window);
        server.calloutCheck(window);
        server.nameWindow(window);
    }

    const Mark = enum { none, away, working, bell, done, failed, blocked };

    /// A mark goes by the letters beside it: as high as a capital and a
    /// quarter (a disc looks smaller than a letter of its height), its middle
    /// at the middle of the capitals. In pixels; D and the capitals' height
    /// are both even or both odd, so the middle falls on a whole pixel.
    fn markSize(font: text.Font) struct { d: i32, gap: i32, cap: i32 } {
        const cap = font.capHeight();
        const over: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(cap)) * 0.125));
        const d = cap + 2 * over;
        return .{ .d = d, .gap = @max(2, @divTrunc(cap * 6 + 5, 10)), .cap = cap };
    }

    /// The shapes of the marks, over the unit square. A disc calls for the
    /// user (what is cut out of it says why), a ring is at work.
    const shapes = struct {
        fn far(x: f32, y: f32, cx: f32, cy: f32) f32 {
            return @sqrt((x - cx) * (x - cx) + (y - cy) * (y - cy));
        }
        /// How far X, Y is from the stroke between two points.
        fn stroke(x: f32, y: f32, ax: f32, ay: f32, bx: f32, by: f32) f32 {
            const dx = bx - ax;
            const dy = by - ay;
            const t = std.math.clamp(((x - ax) * dx + (y - ay) * dy) / (dx * dx + dy * dy), 0, 1);
            return far(x, y, ax + t * dx, ay + t * dy);
        }
        fn disc(x: f32, y: f32) bool {
            return far(x, y, 0.5, 0.5) <= 0.5;
        }
        fn ring(x: f32, y: f32) bool {
            const r = far(x, y, 0.5, 0.5);
            return r <= 0.44 and r >= 0.31;
        }
        /// A question mark.
        fn blocked(x: f32, y: f32) bool {
            if (!disc(x, y)) return false;
            const hook = @abs(far(x, y, 0.5, 0.37) - 0.14) <= 0.055 and !(x < 0.5 and y > 0.37);
            const stem = @abs(x - 0.5) <= 0.055 and y >= 0.47 and y <= 0.63;
            const dot = far(x, y, 0.5, 0.78) <= 0.07;
            return !(hook or stem or dot);
        }
        /// A cross.
        fn failed(x: f32, y: f32) bool {
            if (!disc(x, y)) return false;
            return stroke(x, y, 0.31, 0.31, 0.69, 0.69) > 0.06 and stroke(x, y, 0.69, 0.31, 0.31, 0.69) > 0.06;
        }
        /// A check.
        fn done(x: f32, y: f32) bool {
            if (!disc(x, y)) return false;
            return stroke(x, y, 0.26, 0.52, 0.43, 0.69) > 0.06 and stroke(x, y, 0.43, 0.69, 0.75, 0.33) > 0.06;
        }
        /// A magnifying glass.
        fn glass(x: f32, y: f32) bool {
            if (@abs(far(x, y, 0.42, 0.42) - 0.3) <= 0.05) return true;
            return stroke(x, y, 0.66, 0.66, 0.92, 0.92) <= 0.06;
        }
        fn bell(x: f32, y: f32) bool {
            const dx = @abs(x - 0.5);
            if (far(x, y, 0.5, 0.1) <= 0.07) return true; // where it hangs
            if (y <= 0.4) return far(x, y, 0.5, 0.4) <= 0.28;
            if (y <= 0.7) return dx <= 0.28 + (y - 0.4) * 0.3;
            if (y <= 0.79) return dx <= 0.46;
            return far(x, y, 0.5, 0.86) <= 0.1; // the clapper
        }
    };

    /// The marks of WINDOW's tabs, where the bar has left room for them.
    fn drawMarks(server: *Server, window: *Window) void {
        const n = window.tabs.items.len;
        while (window.marks.items.len > n) {
            if (window.marks.pop()) |node| node.node.destroy();
        }
        while (window.marks.items.len < n) {
            const node = window.tree.createSceneBuffer(null) catch return;
            window.marks.append(gpa, node) catch return node.node.destroy();
        }
        const font = server.font orelse {
            for (window.marks.items) |node| node.node.setEnabled(false);
            return;
        };
        // Each is a strip as high as the bar, so that its pixels fall where
        // the bar's own do.
        const m = markSize(font);
        const bh: i32 = @intFromFloat(@round(@as(f32, bar_height) * server.scale));
        const strip: i32 = @intFromFloat(@ceil(@as(f32, @floatFromInt(m.d)) / server.scale));
        const strip_px: i32 = @max(m.d, @as(i32, @intFromFloat(@round(@as(f32, @floatFromInt(strip)) * server.scale))));
        const top = font.baseline(0, bh) - m.cap - @divTrunc(m.d - m.cap, 2);
        const tab_w = tabWidth(window.width, @intCast(@max(n, 1)));
        for (window.tabs.items, window.marks.items, 0..) |tab, node, i| {
            node.node.setEnabled(tab.mark != .none and tab.focus != null);
            if (tab.mark == .none) continue;
            const canvas = text.Canvas.create(strip_px, bh) catch continue;
            defer canvas.drop();
            canvas.shape(0, top, m.d, markColour(tab.mark), markShape(tab.mark));
            node.setBuffer(&canvas.base);
            node.setDestSize(strip, bar_height);
            node.node.setPosition(tab_w * @as(i32, @intCast(i)) + 12, 0);
            node.node.placeAbove(&window.bar.node);
        }
        server.blink();
    }

    /// How long one fading out and in of a mark takes, how many of them a
    /// mark that calls makes when it comes, and how far it fades.
    const blink_ms = 1200;
    const blink_times = 3;
    const blink_low = 0.3;

    /// Every mark as clear as it is at this moment; comes again for as long
    /// as one of them fades.
    fn blink(server: *Server) void {
        const now = nowMs();
        var more = false;
        for (server.windows.items) |window| {
            for (window.tabs.items, 0..) |tab, i| {
                if (i >= window.marks.items.len) break;
                var k: f32 = 1;
                const fades = cfg.blink and switch (tab.mark) {
                    .none, .away, .working => false,
                    // (for as long as it is not answered, unless the tab is before the user)
                    .blocked => now - tab.mark_at < blink_times * blink_ms or !(server.host_focused and server.current == window and window.cur == i),
                    else => now - tab.mark_at < blink_times * blink_ms,
                };
                if (fades) {
                    const phase = @as(f32, @floatFromInt(@mod(now - tab.mark_at, blink_ms))) / blink_ms;
                    k = blink_low + (1 - blink_low) * (0.5 + 0.5 * @cos(2 * std.math.pi * phase));
                    more = true;
                }
                window.marks.items[i].setOpacity(k);
            }
        }
        if (more != server.blinking) {
            server.blinking = more;
            if (server.blink_timer) |timer| timer.timerUpdate(if (more) 66 else 0) catch {};
        }
    }

    fn blinkTimer(server: *Server) c_int {
        server.blinking = false;
        server.blink();
        if (server.blinking) if (server.blink_timer) |timer| timer.timerUpdate(66) catch {};
        return 0;
    }

    fn paneMark(p: *const Pane) Mark {
        const st = &p.status;
        return if (st.state == .blocked) .blocked else if (st.state == .failed) .failed else if (st.state == .done and st.unseen) .done else if (p.bell) .bell else if (st.state == .working) .working else if (st.away) .away else .none;
    }

    /// The most urgent thing among the tab's panes.
    fn tabMark(tab: *Tab) Mark {
        const root = tab.root orelse return .none;
        var panes: std.ArrayList(*Pane) = .empty;
        defer panes.deinit(gpa);
        collect(root, &panes);
        var mark: Mark = .none;
        for (panes.items) |p| {
            const m = paneMark(p);
            if (@intFromEnum(m) > @intFromEnum(mark)) mark = m;
        }
        return mark;
    }

    fn markColour(mark: Mark) Rgb {
        return switch (mark) {
            .blocked, .bell => look.bell,
            .failed => look.failed,
            .done => look.done,
            else => look.fg_dim,
        };
    }

    fn markShape(mark: Mark) *const fn (f32, f32) bool {
        return switch (mark) {
            .blocked => shapes.blocked,
            .failed => shapes.failed,
            .done => shapes.done,
            .bell => shapes.bell,
            else => shapes.ring,
        };
    }

    fn findPane(server: *Server, id: u32) ?*Pane {
        if (id == 0) return null;
        var panes: std.ArrayList(*Pane) = .empty;
        defer panes.deinit(gpa);
        server.allPanes(&panes);
        for (panes.items) |p| if (p.id == id) return p;
        return null;
    }

    /// The user has this pane before them.
    fn lookedAt(server: *Server, pane: *Pane) bool {
        const window = pane.tab.window;
        return server.host_focused and server.current == window and window.currentTab() == pane.tab and pane.tab.focus == pane;
    }

    /// News from the relay about a pane's terminal.
    fn paneNews(server: *Server, ev: *const tty.Event) void {
        const pane = server.findPane(ev.key) orelse return;
        var st = pane.status;
        switch (ev.kind) {
            .closed => st = .{},
            .reset => {
                st.state = .none;
                st.msg_len = 0;
            },
            // Typing answers what was finished or failed.
            .input => if (st.state == .done or st.state == .failed) {
                st.state = .none;
                st.msg_len = 0;
            },
            .report => {
                const report = ev.text();
                if (std.mem.startsWith(u8, report, "7501;")) {
                    if (!readStatus(&st, report[5..])) return;
                    st.speaks = true;
                } else if (std.mem.startsWith(u8, report, "9;4;")) {
                    if (st.speaks) return;
                    var it = std.mem.splitScalar(u8, report[4..], ';');
                    const what = std.fmt.parseInt(u8, it.next() orelse "", 10) catch return;
                    const pr: ?u8 = if (std.fmt.parseInt(u8, it.next() orelse "", 10)) |v| @min(v, 100) else |_| null;
                    st.msg_len = 0;
                    st.kind = .none;
                    st.progress = null;
                    switch (what) {
                        0 => st.state = .none,
                        1 => {
                            st.state = .working;
                            st.progress = pr;
                        },
                        2 => st.state = .failed,
                        3 => st.state = .working,
                        4 => st.state = .paused,
                        else => return,
                    }
                } else if (std.mem.startsWith(u8, report, "133;A")) {
                    // A new prompt: what was at work is not any more.
                    if (st.state != .working and st.state != .blocked) return;
                    st.state = .none;
                    st.msg_len = 0;
                } else if (std.mem.eql(u8, report, "9911;away")) {
                    st = .{ .away = true, .speaks = st.speaks };
                } else if (std.mem.eql(u8, report, "9911;back")) {
                    if (!st.away) return;
                    st.away = false;
                } else return;
            },
        }
        server.setStatus(pane, st);
    }

    fn setStatus(server: *Server, pane: *Pane, new: Status) void {
        const old = pane.status;
        var st = new;
        const into = st.state != old.state or st.kind != old.kind;
        const calls = st.state == .blocked or st.state == .failed or st.state == .done;
        if (!calls) st.unseen = false else if (into) st.unseen = !server.lookedAt(pane);
        st.told_at = old.told_at;
        st.since = if (into or st.away != old.away or old.since == 0) nowMs() else old.since;
        var tell = false;
        if (calls and into and st.unseen and nowMs() - old.told_at > 2000) {
            st.told_at = nowMs();
            tell = true;
            // The window before the user tells it itself, under the tab;
            // any other is told of by the desktop.
            const window = pane.tab.window;
            if (!(server.host_focused and server.current == window)) {
                var word_buf: [32]u8 = undefined;
                var name_buf: [160]u8 = undefined;
                var title_buf: [240]u8 = undefined;
                const title = std.fmt.bufPrint(&title_buf, "{s}: {s}", .{ pane.label(&name_buf), st.word(&word_buf) }) catch "teleportty";
                // (the text is the program's: it is given as text, never as options)
                spawn(&.{ "notify-send", "-a", "teleportty-wl", "--", title, st.text() });
                if (server.host_scale) |hs| {
                    if (window.wlr_output.isWl()) hostscale.attention(hs, window.wlr_output.wlGetSurface());
                }
            }
        }
        pane.status = st;
        // The next thing typed there ends "done" and "error".
        if (st.state == .done or st.state == .failed) tty.wantInput(pane.id);
        server.drawLabel(pane);
        server.drawBar(pane.tab.window);
        if (tell and cfg.callout) {
            server.calloutShow(pane.tab, false);
            server.calloutTick();
        }
    }

    // ------------------------------------------------------------ callout

    /// The callout, if what it is about is still there.
    fn calloutAlive(server: *Server) ?*Callout {
        const c = &(server.callout orelse return null);
        for (server.windows.items) |w| {
            if (w != c.window) continue;
            for (w.tabs.items) |t| if (t == c.tab) return c;
        }
        server.calloutDrop();
        return null;
    }

    /// Away with it, at once.
    fn calloutDrop(server: *Server) void {
        const c = server.callout orelse return;
        server.callout = null;
        c.buf.node.destroy();
    }

    /// TAB is the one the user has before them.
    fn inFront(server: *Server, tab: *Tab) bool {
        return server.host_focused and server.current == tab.window and tab.window.currentTab() == tab;
    }

    /// Tell under TAB what its panes call for (calloutTick is to follow).
    fn calloutShow(server: *Server, tab: *Tab, hover: bool) void {
        if (server.palette != null or server.chooser != null or tab.window.listing) return;
        const now = nowMs();
        const stay: i64 = if (hover) Callout.hold_ms else Callout.stay_ms;
        if (server.calloutAlive()) |c| {
            if (c.tab == tab) {
                if (c.going_at != 0) {
                    c.going_at = 0;
                    c.shown_at = now - Callout.in_ms;
                    c.hover = hover;
                }
                if (hover == c.hover) c.until = now + stay;
                return server.calloutDraw();
            }
            server.calloutDrop();
        }
        const buf = tab.window.tree.createSceneBuffer(null) catch return;
        buf.setOpacity(0);
        server.callout = .{
            .window = tab.window,
            .tab = tab,
            .buf = buf,
            .hover = hover,
            .was_before = server.inFront(tab),
            .shown_at = now,
            .until = now + stay,
        };
        server.calloutDraw();
    }

    /// WINDOW's bar was drawn again: what the callout tells may have changed,
    /// or the user may have gone to see for themselves.
    fn calloutCheck(server: *Server, window: *Window) void {
        const c = server.calloutAlive() orelse return;
        if (c.window != window) return;
        const here = server.inFront(c.tab);
        if (!c.hover and here and !c.was_before) return server.calloutDrop();
        if (!here) c.was_before = false;
        server.calloutDraw();
    }

    /// The pointer is on the callout.
    fn calloutUnder(server: *Server) ?*Callout {
        const c = server.calloutAlive() orelse return null;
        if (c.going_at != 0) return null;
        const x = server.cursor.x - @as(f64, @floatFromInt(c.window.x + c.x));
        const y = server.cursor.y - @as(f64, @floatFromInt(c.window.y + c.y));
        if (x < 0 or y < 0 or x >= @as(f64, @floatFromInt(c.w)) or y >= @as(f64, @floatFromInt(c.h))) return null;
        if (server.windowAt(server.cursor.x, server.cursor.y) != c.window) return null;
        return c;
    }

    /// The pointer has moved. True: it is on the callout, which keeps what
    /// is under it from hearing of it.
    fn calloutPointer(server: *Server) bool {
        const now = nowMs();
        server.pointer_at = now;
        if (server.calloutUnder()) |c| {
            if (c.hover) c.until = now + Callout.hold_ms;
            return true;
        }
        var on: ?*Tab = null;
        if (server.windowAt(server.cursor.x, server.cursor.y)) |window| {
            const x = server.cursor.x - @as(f64, @floatFromInt(window.x));
            const y = server.cursor.y - @as(f64, @floatFromInt(window.y));
            const n = window.tabs.items.len;
            if (!window.listing and n > 0 and x >= 0 and y >= 0 and y < bar_height) {
                const i: usize = @intFromFloat(x / @as(f64, @floatFromInt(tabWidth(window.width, @intCast(n)))));
                if (i < n) on = window.tabs.items[i];
            }
        }
        if (on != server.hover_tab) {
            server.hover_tab = on;
            server.hover_at = now;
            server.hover_quiet = false;
        }
        if (server.calloutAlive()) |c| {
            if (c.hover and c.going_at == 0) {
                if (on == c.tab) c.until = now + Callout.hold_ms else c.going_at = now;
            }
        }
        if (server.hover_tab != null or server.callout != null) server.calloutTick();
        return false;
    }

    /// A click on a tab, or a key: a callout the pointer brought goes, and
    /// does not come again until the pointer has been elsewhere.
    fn calloutQuiet(server: *Server) void {
        if (server.hover_tab != null) server.hover_quiet = true;
        const c = server.calloutAlive() orelse return;
        if (!c.hover or c.going_at != 0) return;
        c.going_at = nowMs();
        server.calloutTick();
    }

    /// A press on the callout: to the pane that part of it is about.
    fn calloutClick(server: *Server, c: *Callout) void {
        const y: i32 = @intFromFloat(server.cursor.y - @as(f64, @floatFromInt(c.window.y + c.y)));
        var id: u32 = if (c.n_rows > 0) c.rows[0].pane else 0;
        for (c.rows[0..c.n_rows]) |row| {
            if (y >= row.y0 and y < row.y1) id = row.pane;
        }
        server.calloutDrop();
        server.hover_quiet = true;
        const pane = server.findPane(id) orelse return;
        _ = server.goTo(pane.host, pane.session);
        server.syncFocus();
    }

    fn calloutTimer(server: *Server) c_int {
        server.calloutTick();
        return 0;
    }

    /// The callout as it is to be at this moment (coming, there, going,
    /// gone), and the timer set for when that changes next.
    fn calloutTick(server: *Server) void {
        const now = nowMs();
        var next: i64 = 0;
        const sooner = struct {
            fn f(a: i64, b: i64) i64 {
                return if (a == 0) @max(1, b) else @min(a, @max(1, b));
            }
        }.f;
        // The pointer resting on a tab that has something to tell.
        if (server.hover_tab) |tab| if (!server.hover_quiet and server.palette == null) {
            const exists = for (server.windows.items) |w| {
                if (std.mem.indexOfScalar(*Tab, w.tabs.items, tab) != null) break true;
            } else false;
            const shown = if (server.calloutAlive()) |c| c.tab == tab and c.going_at == 0 else false;
            if (!exists) {
                server.hover_tab = null;
            } else if (!shown and tabMark(tab) != .none) {
                if (now - server.hover_at >= Callout.rest_ms) server.calloutShow(tab, true) else next = sooner(next, Callout.rest_ms - (now - server.hover_at));
            }
        };
        if (server.calloutAlive()) |c| {
            if (c.going_at == 0 and now >= c.until) {
                // (one that came by itself stays under a pointer that still moves)
                const held = !c.hover and now - server.pointer_at < Callout.hold_ms and (server.calloutUnder() != null or server.hover_tab == c.tab);
                if (held) c.until = now + 1000 else c.going_at = now;
            }
            if (c.going_at != 0) {
                const k = 1 - @as(f32, @floatFromInt(now - c.going_at)) / Callout.out_ms;
                if (k <= 0) {
                    server.calloutDrop();
                } else {
                    c.buf.setOpacity(k);
                    next = sooner(next, 33);
                }
            } else {
                const k = @min(1, @as(f32, @floatFromInt(now - c.shown_at)) / Callout.in_ms);
                c.buf.setOpacity(k);
                next = sooner(next, if (k < 1) 33 else c.until - now);
            }
        }
        if (server.callout_timer) |timer| timer.timerUpdate(@intCast(next)) catch {};
    }

    /// TEXT in at most three lines of LIMIT pixels, broken at spaces where
    /// there are any. CUT: there was more than they hold.
    fn wrap(font: text.Font, str: []const u8, limit: i32, out: *[3][]const u8) struct { n: usize, cut: bool } {
        var rest = str;
        var n: usize = 0;
        while (rest.len > 0 and n < out.len) {
            const fit = font.measure(rest, limit);
            if (fit.bytes == rest.len) {
                out[n] = rest;
                return .{ .n = n + 1, .cut = false };
            }
            if (n == out.len - 1) {
                out[n] = rest[0..font.measure(rest, limit - font.measure("…", limit).width).bytes];
                return .{ .n = n + 1, .cut = true };
            }
            var end = fit.bytes;
            if (std.mem.lastIndexOfScalar(u8, rest[0..end], ' ')) |sp| {
                if (sp > 0) end = sp;
            }
            if (end == 0) break;
            out[n] = rest[0..end];
            n += 1;
            rest = rest[end..];
            while (rest.len > 0 and rest[0] == ' ') rest = rest[1..];
        }
        return .{ .n = n, .cut = false };
    }

    /// The outline of the callout: a box with round corners under a caret.
    const Bubble = struct {
        w: f32,
        h: f32,
        /// How high the caret is, and where its tip is.
        caret: f32,
        tip: f32,
        radius: f32,
        /// How far inside the outline.
        inset: f32 = 0,

        fn in(b: Bubble, x: f32, y: f32) bool {
            if (y <= b.caret + b.inset + 1 and @abs(x - b.tip) <= y - b.inset * 1.4142) return true;
            const r = b.radius - b.inset;
            const qx = @abs(x - b.w / 2) - (b.w / 2 - b.inset - r);
            const qy = @abs(y - (b.caret + b.h) / 2) - ((b.h - b.caret) / 2 - b.inset - r);
            const ox = @max(qx, 0);
            const oy = @max(qy, 0);
            return @sqrt(ox * ox + oy * oy) + @min(@max(qx, qy), 0) <= r;
        }
    };

    /// Draw the callout for what its tab's panes call for now, and put it
    /// under the tab. Nothing calls any more: it goes.
    fn calloutDraw(server: *Server) void {
        const c = server.calloutAlive() orelse return;
        server.loadFont();
        const font = server.font orelse return server.calloutDrop();
        const window = c.window;
        const tab = c.tab;

        // The panes that have something to tell, the most urgent first.
        var all: std.ArrayList(*Pane) = .empty;
        defer all.deinit(gpa);
        collect(tab.root, &all);
        var panes: [Callout.max_rows]*Pane = undefined;
        var n: usize = 0;
        for (all.items) |p| {
            const m = @intFromEnum(paneMark(p));
            if (m == 0) continue;
            var at = n;
            while (at > 0 and @intFromEnum(paneMark(panes[at - 1])) < m) at -= 1;
            if (at >= panes.len) continue;
            if (n < panes.len) n += 1;
            var k = n - 1;
            while (k > at) : (k -= 1) panes[k] = panes[k - 1];
            panes[at] = p;
        }
        if (n == 0) return server.calloutDrop();
        const several = all.items.len > 1;

        const scale = server.scale;
        const px = struct {
            fn f(v: i32, s: f32) i32 {
                return @intFromFloat(@round(@as(f32, @floatFromInt(v)) * s));
            }
        }.f;
        const m = markSize(font);
        const lh = font.height();
        const pad_x = px(12, scale);
        const row_gap = px(3, scale);
        const between = px(8, scale);
        const line = @max(1, px(1, scale));
        const caret = px(6, scale);
        const wide = @max(120, @min(320, window.width - 8));
        const w = px(wide, scale);
        const inner = w - 2 * pad_x;

        // What each part says, and how high that makes the whole.
        const Part = struct { lines: [3][]const u8 = undefined, n: usize = 0, cut: bool = false };
        var parts: [Callout.max_rows]Part = undefined;
        var h = caret + px(9, scale);
        for (panes[0..n], 0..) |p, i| {
            parts[i] = .{};
            const wr = wrap(font, p.status.text(), inner, &parts[i].lines);
            const tells = switch (paneMark(p)) {
                .blocked, .failed, .done, .working => true,
                else => false,
            };
            if (tells) {
                parts[i].n = wr.n;
                parts[i].cut = wr.cut;
            }
            if (i > 0) h += 2 * between + line;
            h += lh;
            if (parts[i].n > 0) h += row_gap + @as(i32, @intCast(parts[i].n)) * lh;
            if (!several) h += row_gap + lh;
        }
        h += px(10, scale);
        const high: i32 = @intFromFloat(@ceil(@as(f32, @floatFromInt(h)) / scale));
        const canvas = text.Canvas.create(w, @max(h, px(high, scale))) catch return;
        defer canvas.drop();

        // Where it goes: at the tab's left edge, but all of it in the window;
        // the caret stays under the tab's mark.
        const index: i32 = @intCast(std.mem.indexOfScalar(*Tab, window.tabs.items, tab) orelse 0);
        const x0 = tabWidth(window.width, @intCast(window.tabs.items.len)) * index;
        const bx = @max(4, @min(x0, window.width - 4 - wide));
        const radius = px(8, scale);
        const tip = std.math.clamp(px(x0 + 12 - bx, scale) + @divTrunc(m.d, 2), radius + caret + line, w - radius - caret - line);
        var bubble: Bubble = .{
            .w = @floatFromInt(w),
            .h = @floatFromInt(h),
            .caret = @floatFromInt(caret),
            .tip = @as(f32, @floatFromInt(tip)) + 0.5,
            .radius = @floatFromInt(radius),
        };
        canvas.paint(0, 0, w, h, look.callout_edge, bubble, Bubble.in);
        bubble.inset = @floatFromInt(line);
        canvas.paint(0, 0, w, h, look.callout, bubble, Bubble.in);

        const now = nowMs();
        var y = caret + px(9, scale);
        c.n_rows = n;
        for (panes[0..n], 0..) |p, i| {
            const mark = paneMark(p);
            if (i > 0) {
                canvas.fill(pad_x, y + between, inner, line, look.callout_edge);
                y += 2 * between + line;
            }
            const top = y;
            // The mark and what it means; at the right, since when (or, among
            // several panes, which one).
            canvas.shape(pad_x, font.baseline(y, lh) - m.cap - @divTrunc(m.d - m.cap, 2), m.d, markColour(mark), markShape(mark));
            var name_buf: [160]u8 = undefined;
            var ago_buf: [32]u8 = undefined;
            const since = if (mark == .bell) p.bell_at else p.status.since;
            const secs = @divTrunc(now - since, 1000);
            const right: []const u8 = if (several) p.label(&name_buf) else if (since == 0) "" else if (secs < 60) "just now" else if (secs < 3600)
                (std.fmt.bufPrint(&ago_buf, "{d} min ago", .{@divTrunc(secs, 60)}) catch "")
            else
                (std.fmt.bufPrint(&ago_buf, "{d} h ago", .{@divTrunc(secs, 3600)}) catch "");
            const rm = font.measure(right, @divTrunc(inner, 2));
            const right_x = w - pad_x - rm.width;
            _ = canvas.text(font, right[0..rm.bytes], right_x, y, lh, w - pad_x, look.fg_dim);
            var title_buf: [32]u8 = undefined;
            const title: []const u8 = switch (mark) {
                .blocked => "Waiting for an answer",
                .failed => "Failed",
                .done => "Done",
                .bell => "Bell",
                .working => if (p.status.progress) |pr| (std.fmt.bufPrint(&title_buf, "Working {d}%", .{pr}) catch "Working") else "Working",
                .away => "Reconnecting",
                .none => "",
            };
            _ = canvas.text(font, title, pad_x + m.d + m.gap, y, lh, right_x - px(8, scale), markColour(mark));
            y += lh;
            // The program's own words.
            if (parts[i].n > 0) y += row_gap;
            for (parts[i].lines[0..parts[i].n], 0..) |l, li| {
                const pen = canvas.text(font, l, pad_x, y, lh, w - pad_x, look.fg);
                if (parts[i].cut and li == parts[i].n - 1) _ = canvas.text(font, "…", pen, y, lh, w - pad_x + px(2, scale), look.fg);
                y += lh;
            }
            if (!several) {
                // Which session it is, and the key that goes there.
                y += row_gap;
                var foot_buf: [240]u8 = undefined;
                var key_buf: [64]u8 = undefined;
                var key: []const u8 = "";
                for (bindings.items) |b| {
                    if (b.action == .next_attention) {
                        key = keyText(&key_buf, b);
                        break;
                    }
                }
                const foot = if (key.len > 0 and mark != .working and mark != .away)
                    (std.fmt.bufPrint(&foot_buf, "{s} · {s} goes there", .{ p.label(&name_buf), key }) catch p.session)
                else
                    p.label(&name_buf);
                _ = canvas.text(font, foot, pad_x, y, lh, w - pad_x, look.fg_dim);
                y += lh;
            }
            const y0: i32 = @intFromFloat(@as(f32, @floatFromInt(top - (if (i > 0) between else 0))) / scale);
            const y1: i32 = @intFromFloat(@ceil(@as(f32, @floatFromInt(y + between)) / scale));
            c.rows[i] = .{ .y0 = y0, .y1 = y1, .pane = p.id };
        }

        c.buf.setBuffer(&canvas.base);
        c.buf.setDestSize(wide, high);
        c.buf.node.setPosition(bx, bar_height);
        c.buf.node.raiseToTop();
        c.x = bx;
        c.y = bar_height;
        c.w = wide;
        c.h = high;
    }

    /// One OSC 7501 report (`key=value:key=value`) laid over ST. False: it
    /// is not a report to act on (over a limit, or not understood).
    fn readStatus(st: *Status, report: []const u8) bool {
        var state: ?State = null;
        var clear = false;
        var kind: @TypeOf(st.kind) = .none;
        var progress: ?u8 = null;
        var msg: [200]u8 = undefined;
        var msg_len: usize = 0;
        var fields = std.mem.splitScalar(u8, report, ':');
        while (fields.next()) |field| {
            const eq = std.mem.indexOfScalar(u8, field, '=') orelse continue;
            const key = field[0..eq];
            const value = field[eq + 1 ..];
            const is = std.mem.eql;
            if (is(u8, key, "state")) {
                if (is(u8, value, "idle") or is(u8, value, "clear")) {
                    clear = true;
                } else if (is(u8, value, "working")) {
                    state = .working;
                } else if (is(u8, value, "blocked")) {
                    state = .blocked;
                } else if (is(u8, value, "done")) {
                    state = .done;
                } else if (is(u8, value, "error")) {
                    state = .failed;
                } else return false;
            } else if (is(u8, key, "kind")) {
                kind = if (is(u8, value, "permission")) .permission else if (is(u8, value, "question")) .question else if (is(u8, value, "auth")) .auth else .none;
            } else if (is(u8, key, "progress")) {
                const v = std.fmt.parseInt(u8, value, 10) catch return false;
                if (v > 100) return false;
                progress = v;
            } else if (is(u8, key, "msg")) {
                // One line of text, base64; shown as text, cut to what fits.
                var raw: [768]u8 = undefined;
                const dec = std.base64.standard.Decoder;
                const n = dec.calcSizeForSlice(value) catch return false;
                if (n > raw.len) return false;
                dec.decode(raw[0..n], value) catch return false;
                if (!std.unicode.utf8ValidateSlice(raw[0..n])) return false;
                for (raw[0..n]) |c| if (c < 0x20 or c == 0x7f) return false;
                var keep = @min(n, msg.len);
                while (keep > 0 and keep < n and raw[keep] & 0xc0 == 0x80) keep -= 1;
                @memcpy(msg[0..keep], raw[0..keep]);
                msg_len = keep;
            }
        }
        if (clear) {
            st.state = .none;
            st.kind = .none;
            st.progress = null;
            st.msg_len = 0;
            return true;
        }
        st.state = state orelse return false;
        st.kind = if (st.state == .blocked) kind else .none;
        st.progress = if (st.state == .working) progress else null;
        st.msg = msg;
        st.msg_len = msg_len;
        return true;
    }

    /// Go to the next pane that needs the user: blocked ones first, then
    /// failed ones, finished ones not seen yet, bells; round again.
    fn nextAttention(server: *Server) void {
        var panes: std.ArrayList(*Pane) = .empty;
        defer panes.deinit(gpa);
        server.allPanes(&panes);
        var here: usize = panes.items.len;
        if (server.current) |w| if (w.currentTab()) |t| {
            for (panes.items, 0..) |p, i| if (t.focus == p) {
                here = i;
            };
        };
        var best: ?*Pane = null;
        var best_rank: usize = std.math.maxInt(usize);
        const n = panes.items.len;
        for (0..n) |k| {
            // (from the one after this, so that the same urgency goes round)
            const i = if (here < n) (here + 1 + k) % n else k;
            const p = panes.items[i];
            if (here < n and i == here) continue;
            var u: usize = p.status.urgency();
            if (u == 0 and p.bell) u = 4;
            if (u == 0) continue;
            const rank = u * (n + 1) + k;
            if (rank < best_rank) {
                best_rank = rank;
                best = p;
            }
        }
        const p = best orelse return;
        _ = server.goTo(p.host, p.session);
    }

    /// The desktop's name for the window: what its current terminal shows.
    fn nameWindow(server: *Server, window: *Window) void {
        if (!window.wlr_output.isWl()) return;
        var buf: [200]u8 = undefined;
        var text_buf: [400]u8 = undefined;
        var what: []const u8 = "";
        if (window.currentTab()) |tab| what = tab.text(&text_buf);
        if (what.len > 150) {
            var n: usize = 150;
            while (n > 0 and what[n] & 0xc0 == 0x80) n -= 1;
            what = what[0..n];
        }
        // A workspace that has a name is known by it on the desktop.
        const app: []const u8 = if (server.ws.name.len > 0 and server.ws.name.len <= 40) server.ws.name else "teleportty-wl";
        const title = (if (what.len > 0)
            std.fmt.bufPrintSentinel(&buf, "{s} — {s}", .{ what, app }, 0)
        else
            std.fmt.bufPrintSentinel(&buf, "{s}", .{app}, 0)) catch return;
        if (std.mem.eql(u8, title, window.title[0..window.title_len])) return;
        @memcpy(window.title[0..title.len], title);
        window.title_len = title.len;
        window.wlr_output.wlSetTitle(title.ptr);
    }

    /// Keyboard focus follows: the window's current tab's focused pane.
    fn syncFocus(server: *Server) void {
        // The palette belongs to the window it was opened in.
        if (server.palette) |p| if (server.current != p.window) return server.closePalette();
        var target: ?*Toplevel = null;
        if (server.host_focused) if (server.current) |window| {
            if (window.currentTab()) |tab| {
                if (tab.focus) |pane| {
                    if (pane.toplevel) |t| {
                        if (t.mapped) target = t;
                    }
                    if (target != null and (pane.bell or pane.status.unseen)) {
                        pane.bell = false;
                        pane.status.unseen = false;
                        server.drawBar(window);
                    }
                }
            }
        };
        // While the palette is there, what is typed is the palette's.
        if (server.host_focused) if (server.palette) |p| if (p.toplevel) |t| {
            if (t.mapped) target = t;
        };
        server.ime.focus(if (target) |t| t.xdg_toplevel.base.surface else null, server.imeOrigin(target));
        if (server.active == target) return;
        if (server.active) |old| {
            _ = old.xdg_toplevel.setActivated(false);
            // (looked at until now)
            if (old.pane) |pane| server.noteViewed(pane);
        }
        server.active = target;
        const t = target orelse {
            server.seat.keyboardClearFocus();
            return;
        };
        _ = t.xdg_toplevel.setActivated(true);
        if (t.pane) |pane| server.noteViewed(pane);
        const surface = t.xdg_toplevel.base.surface;
        server.enter(surface);
    }

    fn enter(server: *Server, surface: *wlr.Surface) void {
        if (server.seat.getKeyboard()) |kb| {
            server.seat.keyboardNotifyEnter(surface, kb.keycodes[0..kb.num_keycodes], &kb.modifiers);
            server.entered = kb.keymap != null;
        } else {
            server.seat.keyboardNotifyEnter(surface, &.{}, null);
            server.entered = false;
        }
    }

    /// The focused pane got its focus before the seat had a usable keyboard,
    /// so it was never told: tell it now, before the first key reaches it.
    fn ensureEntered(server: *Server) void {
        if (server.entered) return;
        const t = server.active orelse return;
        server.seat.keyboardClearFocus();
        // Without the key that brought us here: it is delivered right after,
        // and a key already down at enter is not typed by the client.
        const surface = t.xdg_toplevel.base.surface;
        if (server.seat.getKeyboard()) |kb| {
            server.seat.keyboardNotifyEnter(surface, &.{}, &kb.modifiers);
            server.entered = true;
        } else server.enter(surface);
    }

    /// Show the input method's panel as a popup of the desktop, which places
    /// it and may let it reach outside the window. Only when
    /// the window is one of a desktop that is spoken to in its own units.
    fn imePanelShow(ctx: *anyopaque, shown: *const @import("ime.zig").Shown) bool {
        const server: *Server = @ptrCast(@alignCast(ctx));
        const hs = server.host_scale orelse return false;
        const window = server.current orelse return false;
        if (window.host == null or !window.wlr_output.isWl()) return false;
        const parent = hostscale.windowXdgSurface(window.wlr_output, @sizeOf(wlr.Output), window.wlr_output.wlGetSurface()) orelse return false;
        // (the anchor must lie in the window)
        const ax = std.math.clamp(shown.anchor.x - window.x, 0, @max(window.width - 1, 0));
        const ay = std.math.clamp(shown.anchor.y - window.y, 0, @max(window.height - 1, 0));
        return hostscale.panelShow(hs, parent, &.{
            .pixels = shown.pixels,
            .tex_w = shown.tex_w,
            .tex_h = shown.tex_h,
            .w = shown.w,
            .h = shown.h,
            .ax = ax,
            .ay = ay,
            .aw = std.math.clamp(shown.anchor.width, 1, window.width - ax),
            .ah = std.math.clamp(shown.anchor.height, 1, window.height - ay),
            .serial = shown.serial,
        });
    }

    fn imePanelHide(ctx: *anyopaque) void {
        const server: *Server = @ptrCast(@alignCast(ctx));
        if (server.host_scale) |hs| hostscale.panelHide(hs);
    }

    fn imeOrigin(server: *Server, target: ?*Toplevel) @import("ime.zig").Origin {
        const window = server.current orelse return .{ .x = 0, .y = 0, .max_w = 0, .max_h = 0 };
        var x = window.x;
        var y = window.y;
        if (target) |t| {
            if (t.pane) |pane| {
                x += pane.box.x;
                y += pane.box.y;
            } else if (server.palette) |p| if (p.toplevel == t) {
                x += p.box.x;
                y += p.box.y;
            };
        }
        return .{ .x = x, .y = y, .max_w = window.x + window.width, .max_h = window.y + window.height };
    }

    // ------------------------------------------------------------ actions

    fn run(server: *Server, action: Action) void {
        if (action == .new_window) {
            // Asked by a key: the name is asked first (where it can be).
            const w = server.current orelse return server.newWindow("");
            if (w.listing or !server.foot_ready) return server.newWindow("");
            if (server.palette != null) server.closePalette();
            return server.openPalette(w, "new-window");
        }
        if (action == .new_once_window) {
            const w = server.current orelse return;
            if (w.listing or !server.foot_ready) {
                _ = server.newOnceWindow("");
                return;
            }
            if (server.palette != null) server.closePalette();
            return server.openPalette(w, "new-window --once");
        }
        const window = server.current orelse return;
        const tab = window.currentTab();
        const n = window.tabs.items.len;
        switch (action) {
            .new_tab => {
                const host = if (tab) |t| (if (t.focus) |p| p.host else hostname) else hostname;
                server.newTab(window, host, null) catch |err| log.err("new tab: {}", .{err});
            },
            .close_tab => if (tab) |t| server.closeTab(t),
            .next_tab => if (n > 0) {
                window.cur = (window.cur + 1) % n;
            },
            .prev_tab => if (n > 0) {
                window.cur = (window.cur + n - 1) % n;
            },
            .goto_tab => |i| if (i < n) {
                window.cur = i;
            },
            .last_tab => if (n > 0) {
                window.cur = n - 1;
            },
            .split => |dir| if (tab) |t| {
                if (t.focus) |p| {
                    _ = server.splitPane(p, dir, p.host, null) catch |err| log.err("split: {}", .{err});
                }
            },
            .focus => |side| if (tab) |t| {
                if (t.focus) |p| {
                    if (!t.zoom) {
                        if (neighbour(t, p, side)) |q| t.focus = q;
                    }
                }
            },
            .zoom => if (tab) |t| {
                t.zoom = !t.zoom;
            },
            .new_window, .new_once_window => unreachable,
            .window_list => {
                if (server.chooser != null) server.closeChooser() else server.openChooser(window);
                return;
            },
            .palette => {
                if (server.palette != null) server.closePalette() else if (window.listing) server.showList(window) else server.openPalette(window, null);
                return;
            },
            .palette_at => |at| {
                if (server.palette != null) server.closePalette();
                server.openPalette(window, switch (at) {
                    .rename_window => "rename-window",
                    .delete_window => "delete-window",
                    .move_tab => "?Move tab to ",
                });
                return;
            },
            .move_tab_new => {
                if (tab) |t| if (n > 1) {
                    server.moving = t;
                    server.createOutput();
                };
                return;
            },
            .reconnect => return server.reconnectNow(),
            .next_attention => return server.nextAttention(),
            .close_window => {
                // As the close button: the window goes, its sessions stay.
                window.wlr_output.destroy();
                return;
            },
            .quit => {
                // (one-time terminals would end with it: asked first)
                if (!server.askFirst("quit --force")) server.leave();
                return;
            },
        }
        server.arrange(window);
    }

    // ------------------------------------------------------------ state

    /// Detach: keep the layout on disk and the sessions in zmx, close the window.
    fn leave(server: *Server) void {
        server.viewedNow();
        server.saveNow();
        server.leaving = true;
        server.wl_server.terminate();
    }

    fn onSignal(_: c_int, server: *Server) c_int {
        server.leave();
        return 0;
    }

    fn saveTimer(server: *Server) c_int {
        if (!server.leaving) server.saveNow();
        return 0;
    }

    fn loadState(server: *Server) void {
        if (getenv("TELEPORTTY_STATE")) |p| {
            server.state_path = gpa.dupeSentinel(u8, p, 0) catch return;
        } else {
            const dir = stateDir(true) orelse return;
            server.state_path = std.fmt.allocPrintSentinel(gpa, "{s}/{s}.json", .{ dir, instanceName() }, 0) catch return;
        }

        var fd = std.c.open(server.state_path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
        if (fd < 0 and std.mem.endsWith(u8, server.state_path, "/main.json")) {
            // Written by the first version, which knew one window.
            var old_buf: [600]u8 = undefined;
            const dir = server.state_path[0 .. server.state_path.len - "main.json".len];
            const old = std.fmt.bufPrintSentinel(&old_buf, "{s}window.json", .{dir}, 0) catch return;
            fd = std.c.open(old, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
        }
        if (fd < 0) return;
        defer _ = std.c.close(fd);
        const buf = gpa.alloc(u8, 256 * 1024) catch return;
        defer gpa.free(buf);
        var len: usize = 0;
        while (len < buf.len) {
            const r = std.c.read(fd, buf[len..].ptr, buf.len - len);
            if (r <= 0) break;
            len += @intCast(r);
        }
        server.last_saved = gpa.dupe(u8, buf[0..len]) catch return;
        const parsed = std.json.parseFromSlice(std.json.Value, gpa, buf[0..len], .{ .allocate = .alloc_always }) catch |err| {
            log.err("{s}: not read: {}", .{ server.state_path, err });
            return;
        };
        defer parsed.deinit();
        if (parsed.value != .object) return;
        if (parsed.value.object.get("workspace")) |w| if (w == .object) {
            const o = w.object;
            if (o.get("uuid")) |v| if (v == .string and uuidOk(v.string)) {
                @memcpy(&server.ws.uuid, v.string);
                server.ws.has_uuid = true;
            };
            if (o.get("shared")) |v| server.ws.shared = v == .bool and v.bool and server.ws.has_uuid;
            if (o.get("name")) |v| if (v == .string) {
                var name_buf: [64]u8 = undefined;
                server.ws.name = gpa.dupe(u8, cleanName(&name_buf, v.string)) catch &.{};
            };
            server.ws.revision = jsonU64(o.get("revision"));
            server.ws.updated_at = jsonU64(o.get("updated_at"));
            if (o.get("hosts")) |v| if (v == .array) {
                server.ws.hosts = std.json.Stringify.valueAlloc(gpa, v, .{}) catch &.{};
            };
            if (o.get("order")) |v| if (v == .array) {
                for (v.array.items) |id| {
                    if (id != .string or !idOk(id.string)) continue;
                    const copy = gpa.dupe(u8, id.string) catch continue;
                    server.order.append(gpa, copy) catch gpa.free(copy);
                }
            };
        };
        if (parsed.value.object.get("deleted")) |dv| if (dv == .object) {
            var it = dv.object.iterator();
            while (it.next()) |e| {
                if (!idOk(e.key_ptr.*)) continue;
                // Kept so that an old copy on some relay does not bring the
                // window back; after half a year no such copy is expected.
                if (nowUnix() -| jsonU64(e.value_ptr.*) > deleted_keep) continue;
                const copy = gpa.dupe(u8, e.key_ptr.*) catch continue;
                server.deleted.append(gpa, .{ .id = copy, .at = jsonU64(e.value_ptr.*) }) catch gpa.free(copy);
            }
        };
        if (parsed.value.object.get("viewed")) |vv| if (vv == .object) {
            var it = vv.object.iterator();
            while (it.next()) |e| {
                if (viewedKeyOk(e.key_ptr.*)) _ = server.viewedPut(e.key_ptr.*, jsonU64(e.value_ptr.*));
            }
            server.viewedTrim();
        };
        const ws = parsed.value.object.get("windows") orelse {
            // The first format held one window, with its fields at the top.
            if (parsed.value.object.get("tabs") != null) server.keepRecord(parsed.value);
            return;
        };
        if (ws != .array) return;
        for (ws.array.items) |w| server.keepRecord(w);
    }

    /// A window read from the state: to be opened now, or kept for the list.
    fn keepRecord(server: *Server, v: std.json.Value) void {
        if (v != .object) return;
        const record = std.json.Stringify.valueAlloc(gpa, v, .{}) catch return;
        // (a start that shows the list opens none by itself)
        const open = !start_list and (if (v.object.get("open")) |o| (o != .bool or o.bool) else true);
        const list = if (open) &server.to_open else &server.detached;
        list.append(gpa, record) catch gpa.free(record);
    }

    /// The id in RECORD, copied to BUF ("" when it has none that fits).
    fn recordId(record: []const u8, buf: *[64]u8) []const u8 {
        const parsed = std.json.parseFromSlice(std.json.Value, gpa, record, .{ .allocate = .alloc_always }) catch return "";
        defer parsed.deinit();
        if (parsed.value != .object) return "";
        const v = parsed.value.object.get("id") orelse return "";
        if (v != .string or !idOk(v.string) or v.string.len > buf.len) return "";
        @memcpy(buf[0..v.string.len], v.string);
        return buf[0..v.string.len];
    }

    fn recordSize(record: []const u8) [2]i32 {
        var size = [2]i32{ 1200, 760 };
        const parsed = std.json.parseFromSlice(std.json.Value, gpa, record, .{ .allocate = .alloc_always }) catch return size;
        defer parsed.deinit();
        if (parsed.value != .object) return size;
        const v = parsed.value.object.get("size") orelse return size;
        if (v != .array or v.array.items.len != 2) return size;
        for (v.array.items, 0..) |item, i| {
            if (item == .integer and item.integer >= 200 and item.integer <= 16384) size[i] = @intCast(item.integer);
        }
        return size;
    }

    const Summary = struct {
        id_buf: [64]u8 = undefined,
        id_len: usize = 0,
        name_buf: [64]u8 = undefined,
        name_len: usize = 0,
        rev: u64 = 0,
        at: u64 = 0,
        sessions_buf: [200]u8 = undefined,
        sessions_len: usize = 0,

        fn id(sm: *const Summary) []const u8 {
            return sm.id_buf[0..sm.id_len];
        }
        fn name(sm: *const Summary) []const u8 {
            return sm.name_buf[0..sm.name_len];
        }
        fn sessions(sm: *const Summary) []const u8 {
            return sm.sessions_buf[0..sm.sessions_len];
        }
    };

    /// What the list shows of a closed window: its name and its sessions.
    fn summary(record: []const u8) Summary {
        var sm: Summary = .{};
        const parsed = std.json.parseFromSlice(std.json.Value, gpa, record, .{ .allocate = .alloc_always }) catch return sm;
        defer parsed.deinit();
        if (parsed.value != .object) return sm;
        const o = parsed.value.object;
        if (o.get("id")) |v| if (v == .string and idOk(v.string)) {
            @memcpy(sm.id_buf[0..v.string.len], v.string);
            sm.id_len = v.string.len;
        };
        sm.rev = jsonU64(o.get("revision"));
        sm.at = jsonU64(o.get("updated_at"));
        if (o.get("name")) |v| if (v == .string) {
            sm.name_len = @min(v.string.len, sm.name_buf.len);
            @memcpy(sm.name_buf[0..sm.name_len], v.string[0..sm.name_len]);
        };
        if (o.get("tabs")) |tabs| if (tabs == .array) {
            for (tabs.array.items) |t| {
                if (t == .object) if (t.object.get("layout")) |l| summaryNode(&sm, l);
            }
        };
        return sm;
    }

    fn summaryNode(sm: *Summary, v: std.json.Value) void {
        if (v != .object) return;
        if (v.object.get("pane")) |p| {
            if (p != .object) return;
            const session = p.object.get("session") orelse return;
            const host = p.object.get("host") orelse return;
            if (session != .string or host != .string) return;
            const rest = sm.sessions_buf[sm.sessions_len..];
            const sep: []const u8 = if (sm.sessions_len > 0) ", " else "";
            const piece = (if (std.mem.eql(u8, host.string, hostname))
                std.fmt.bufPrint(rest, "{s}{s}", .{ sep, session.string })
            else
                std.fmt.bufPrint(rest, "{s}{s}:{s}", .{ sep, host.string, session.string })) catch return;
            sm.sessions_len += piece.len;
        } else if (v.object.get("children")) |c| {
            if (c == .array) for (c.array.items) |child| summaryNode(sm, child);
        }
    }

    /// The first "window N" nobody has, open or closed.
    fn nameAnew(server: *Server, window: *Window) void {
        var n: usize = 1;
        while (n < 1000) : (n += 1) {
            var buf: [32]u8 = undefined;
            const candidate = std.fmt.bufPrint(&buf, "window {d}", .{n}) catch return;
            var taken = false;
            for (server.windows.items) |w| {
                if (w != window and std.mem.eql(u8, w.name(), candidate)) taken = true;
            }
            for (server.detached.items) |r| {
                if (std.mem.eql(u8, summary(r).name(), candidate)) taken = true;
            }
            for (server.to_open.items) |r| {
                if (std.mem.eql(u8, summary(r).name(), candidate)) taken = true;
            }
            if (!taken) return window.setName(candidate);
        }
    }

    /// Index in `detached` of the closed window with this id or name.
    fn findClosed(server: *Server, what: []const u8) ?usize {
        for (server.detached.items, 0..) |r, i| {
            const sm = summary(r);
            if (std.mem.eql(u8, sm.id(), what) or std.mem.eql(u8, sm.name(), what)) return i;
        }
        return null;
    }

    /// Show the closed window at INDEX again, in a window of its own.
    fn openClosed(server: *Server, index: usize) void {
        if (index >= server.detached.items.len) return;
        if (server.listingWindow()) |w| {
            // Chosen from the list at start: it is this window.
            const record = server.detached.orderedRemove(index);
            defer gpa.free(record);
            w.listing = false;
            w.dropped = false;
            if (std.json.parseFromSlice(std.json.Value, gpa, record, .{ .allocate = .alloc_always })) |parsed| {
                defer parsed.deinit();
                if (parsed.value == .object) server.restore(w, parsed.value.object);
            } else |_| {}
            if (w.name_len == 0) server.nameAnew(w);
            if (w.tabs.items.len == 0) server.newTab(w, hostname, null) catch {};
            server.current = w;
            server.arrange(w);
            server.saveNow();
            return;
        }
        const record = server.detached.orderedRemove(index);
        server.to_open.append(gpa, record) catch {
            gpa.free(record);
            return;
        };
        const before = server.to_open.items.len;
        server.createOutput();
        if (server.to_open.items.len == before) {
            // No window came: it stays closed.
            if (server.to_open.pop()) |r| server.detached.append(gpa, r) catch gpa.free(r);
        }
    }

    // ------------------------------------------------------------ sharing
    //
    // A shared workspace is kept on Nostr relays as one document per window
    // and one for the index, in the format of the earlier teleportty. The
    // relays are talked to by a child process (sync.zig); here is what is
    // sent and what is done with what comes.
    //
    // Every document carries (revision, updated_at); the higher pair wins,
    // each document on its own. A revision is given when what a window
    // holds differs from what it held at its last revision: nothing has to
    // remember to announce a change.

    fn jsonU64(v: ?std.json.Value) u64 {
        const x = v orelse return 0;
        return if (x == .integer and x.integer >= 0) @intCast(x.integer) else 0;
    }

    fn newer(a: [2]u64, b: [2]u64) bool {
        return a[0] > b[0] or (a[0] == b[0] and a[1] > b[1]);
    }

    /// Share the workspace (it gets its UUID now if it had none): the UUID.
    fn shareOn(server: *Server) []const u8 {
        const ws = &server.ws;
        if (!ws.has_uuid) {
            newUuid(&ws.uuid);
            ws.has_uuid = true;
        }
        ws.shared = true;
        server.shareStart();
        server.saveNow();
        return &ws.uuid;
    }

    // ------------------------------------------------------------ updates
    //
    // A child (`teleportty-wl update check|apply`, update.zig) asks for the
    // latest release and, when told to, puts it in place of the installed
    // file. Here: when it is asked, and what is shown of its answer.

    fn updatesOn(_: *Server) bool {
        if (!cfg.update_check) return false;
        // (tests name another place to ask; a build that is no release never asks)
        if (std.mem.endsWith(u8, version, "-dev") and getenv("TELEPORTTY_UPDATE_URL") == null) return false;
        // Installed where we may not write (a package): not ours to update.
        const dir = std.fs.path.dirname(self_exe) orelse return false;
        var buf: [600]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{dir}, 0) catch return false;
        return std.c.access(z, 2) == 0;
    }

    fn updateTimer(server: *Server) c_int {
        server.updateRun("check");
        server.update_timer.?.timerUpdate(24 * 60 * 60 * 1000) catch {};
        return 0;
    }

    /// WHAT: check, apply; check-dev, apply-dev for the development builds.
    fn updateRun(server: *Server, what: [*:0]const u8) void {
        if (server.updater != null or server.leaving) return;
        server.update_error_len = 0;
        server.update_dev = std.mem.endsWith(u8, std.mem.span(what), "-dev");
        if (server.update_dev) server.dev_found_len = 0;
        server.updater = syncmod.Sync.start(server.wl_server.getEventLoop(), "update", what, server, onUpdateLine, onUpdateGone) catch null;
    }

    /// "1.2.3", or "1.2.3-dev.45" of a development build.
    fn versionText(v: []const u8) bool {
        if (v.len == 0) return false;
        const core = v[0 .. std.mem.indexOf(u8, v, "-dev.") orelse v.len];
        const n = if (core.len < v.len) v[core.len + 5 ..] else "1";
        if (core.len == 0 or n.len == 0) return false;
        for (core) |ch| if (!std.ascii.isDigit(ch) and ch != '.') return false;
        for (n) |ch| if (!std.ascii.isDigit(ch)) return false;
        return true;
    }

    fn onUpdateGone(ctx: *anyopaque) void {
        const server: *Server = @ptrCast(@alignCast(ctx));
        server.updater = null;
        // (the note said "Updating")
        if (!server.leaving) for (server.windows.items) |w| server.drawBar(w);
    }

    fn onUpdateLine(ctx: *anyopaque, line: []const u8) void {
        const server: *Server = @ptrCast(@alignCast(ctx));
        var it = std.mem.splitScalar(u8, line, ' ');
        const word = it.next() orelse return;
        const rest = it.rest();
        if (std.mem.eql(u8, word, "error")) {
            const n = @min(rest.len, server.update_error.len);
            @memcpy(server.update_error[0..n], rest[0..n]);
            server.update_error_len = n;
            log.info("update: {s}", .{rest});
            return;
        }
        if (server.update_dev and !std.mem.eql(u8, word, "installed")) {
            // A development build is known of, or there is none newer:
            // for `msg update` to say. Nothing offers it by itself.
            if (std.mem.eql(u8, word, "available") and !versionText(rest)) return;
            const n = @min(line.len, server.dev_found.len);
            @memcpy(server.dev_found[0..n], line[0..n]);
            server.dev_found_len = n;
            return;
        }
        const state: @TypeOf(server.update_state) = if (std.mem.eql(u8, word, "available")) .available else if (std.mem.eql(u8, word, "installed")) .installed else return;
        if (rest.len == 0 or rest.len > server.update_version.len) return;
        if (!versionText(rest)) return;
        @memcpy(server.update_version[0..rest.len], rest);
        server.update_version_len = rest.len;
        server.update_state = state;
        for (server.windows.items) |w| server.drawBar(w);
    }

    /// A click on the note in the tab bar: fetch the release that is known,
    /// or, once it is installed, start again as it.
    fn noteClicked(server: *Server) void {
        switch (server.update_state) {
            .none => {},
            .available => if (server.updater == null) {
                server.updateRun("apply");
                for (server.windows.items) |w| server.drawBar(w);
            },
            .installed => if (!server.askFirst("restart --force")) server.restartNow(),
        }
    }

    /// What the tab bar says about it ("" for nothing).
    fn updateNote(server: *Server, buf: []u8) []const u8 {
        const v = server.update_version[0..server.update_version_len];
        return switch (server.update_state) {
            .none => "",
            .available => if (server.updater != null)
                std.fmt.bufPrint(buf, "Updating to v{s}...", .{v}) catch ""
            else
                std.fmt.bufPrint(buf, "Update v{s}", .{v}) catch "",
            .installed => std.fmt.bufPrint(buf, "Restart to apply v{s}", .{v}) catch "",
        };
    }

    /// Put everything away and start again, as the file that is installed now.
    fn restartNow(server: *Server) void {
        // The window in use is opened last: the desktop shows the virtual
        // desktop of the window that opened last.
        if (server.current) |w| {
            @memcpy(open_last_buf[0..w.id_len], w.id());
            open_last_len = w.id_len;
        }
        server.restart = true;
        server.leave();
    }

    fn shareStart(server: *Server) void {
        if (server.sync != null or !server.ws.shared or !server.ws.has_uuid or server.leaving) return;
        var uuid: [37]u8 = undefined;
        @memcpy(uuid[0..36], &server.ws.uuid);
        uuid[36] = 0;
        server.sync = syncmod.Sync.start(
            server.wl_server.getEventLoop(),
            "sync",
            @ptrCast(&uuid),
            server,
            onSyncLine,
            onSyncGone,
        ) catch |err| {
            log.err("sharing: could not start the helper: {}", .{err});
            return;
        };
    }

    fn forgetSeen(server: *Server) void {
        var it = server.seen.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        server.seen.clearRetainingCapacity();
        server.viewed_at = 0;
        var vi = server.viewed.valueIterator();
        while (vi.next()) |v| v.there = 0;
        server.sync_ready = false;
    }

    fn shareStop(server: *Server) void {
        if (server.sync) |s| s.stop();
        server.sync = null;
        server.forgetSeen();
        if (server.sync_restart) |t| t.timerUpdate(0) catch {};
    }

    fn onSyncGone(ctx: *anyopaque) void {
        const server: *Server = @ptrCast(@alignCast(ctx));
        server.sync = null;
        server.forgetSeen();
        if (!server.ws.shared or server.leaving) return;
        // It ends only when something is wrong (no program, no network
        // stack, a crash). Try again, less and less often.
        server.sync_fails += 1;
        const wait: c_int = @intCast(@min(60, 5 * server.sync_fails));
        log.err("sharing: the helper ended; starting it again in {d}s", .{wait});
        if (server.sync_restart) |t| t.timerUpdate(wait * 1000) catch {};
    }

    fn syncRestart(server: *Server) c_int {
        server.shareStart();
        return 0;
    }

    fn syncSoon(server: *Server) void {
        if (server.sync == null or !server.sync_ready) return;
        // Not on every step of a dragged divider.
        if (server.sync_timer) |t| t.timerUpdate(2000) catch {};
    }

    fn syncTimer(server: *Server) c_int {
        server.syncTick();
        return 0;
    }

    fn onSyncLine(ctx: *anyopaque, line: []const u8) void {
        const server: *Server = @ptrCast(@alignCast(ctx));
        const parsed = std.json.parseFromSlice(std.json.Value, gpa, line, .{ .allocate = .alloc_always }) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const o = parsed.value.object;
        const ev = o.get("event") orelse return;
        if (ev != .string) return;
        const eq = std.mem.eql;
        if (eq(u8, ev.string, "found")) {
            const d = o.get("d") orelse return;
            const json = o.get("json") orelse return;
            if (d == .string and json == .string) server.mergeRemote(d.string, json.string);
        } else if (eq(u8, ev.string, "ready")) {
            server.sync_ready = true;
            server.sync_fails = 0;
            if (server.list_wait) {
                server.list_wait = false;
                server.listReady();
            } else if (server.adopt_first) server.adoptFirst();
            server.adopt_first = false;
            server.syncTick();
            server.viewedSoon(5);
        } else if (eq(u8, ev.string, "published")) {
            server.sync_ok = @intCast(@min(jsonU64(o.get("ok")), 1000));
            server.sync_of = @intCast(@min(jsonU64(o.get("of")), 1000));
            if (server.sync_ok == 0) log.err("sharing: no relay took the last change", .{});
        } else if (eq(u8, ev.string, "hello")) {
            if (jsonU64(o.get("protocol")) != 1) {
                log.err("sharing: the relay process speaks another protocol; sharing is off", .{});
                server.ws.shared = false;
            }
        } else if (eq(u8, ev.string, "log")) {
            if (o.get("text")) |t| if (t == .string) log.err("sharing: {s}", .{t.string});
        }
    }

    fn orderOf(server: *Server, id: []const u8) usize {
        for (server.order.items, 0..) |o, i| if (std.mem.eql(u8, o, id)) return i;
        return std.math.maxInt(usize);
    }

    fn orderAdd(server: *Server, id: []const u8) void {
        if (!idOk(id) or server.isDeleted(id) or server.orderOf(id) != std.math.maxInt(usize)) return;
        const copy = gpa.dupe(u8, id) catch return;
        server.order.append(gpa, copy) catch gpa.free(copy);
    }

    /// Every window there is has its place in the order (new ones last),
    /// deleted ones have none, and the closed windows are listed by it.
    fn orderFill(server: *Server) void {
        var i: usize = 0;
        while (i < server.order.items.len) {
            if (server.isDeleted(server.order.items[i])) gpa.free(server.order.orderedRemove(i)) else i += 1;
        }
        for (server.windows.items) |w| {
            if (!w.dropped and w.tabs.items.len > 0) server.orderAdd(w.id());
        }
        for (server.detached.items) |r| server.orderAdd(summary(r).id());
        std.mem.sort([]u8, server.detached.items, server, struct {
            fn before(sv: *Server, a: []u8, b: []u8) bool {
                return sv.orderOf(summary(a).id()) < sv.orderOf(summary(b).id());
            }
        }.before);
    }

    fn seenStamp(server: *Server, d: []const u8) [2]u64 {
        return server.seen.get(d) orelse .{ 0, 0 };
    }

    fn noteSeen(server: *Server, d: []const u8, stamp: [2]u64) void {
        if (server.seen.getPtr(d)) |p| {
            if (newer(stamp, p.*)) p.* = stamp;
            return;
        }
        const key = gpa.dupe(u8, d) catch return;
        server.seen.put(gpa, key, stamp) catch gpa.free(key);
    }

    fn isDeleted(server: *Server, id: []const u8) bool {
        for (server.deleted.items) |del| if (std.mem.eql(u8, del.id, id)) return true;
        return false;
    }

    /// The window ID is gone from the workspace for good.
    fn noteDeleted(server: *Server, id: []const u8) void {
        if (!server.ws.has_uuid or !idOk(id) or server.isDeleted(id)) return;
        const copy = gpa.dupe(u8, id) catch return;
        server.deleted.append(gpa, .{ .id = copy, .at = nowUnix() }) catch gpa.free(copy);
        if (server.host_scale) |hs| hostscale.placeForget(hs, id);
    }

    /// The layouts of the window's tabs, as they are saved: what is shared of it.
    fn tabsText(window: *Window, out: *Out) void {
        var first = true;
        for (window.tabs.items) |tab| {
            const root = tab.root orelse continue;
            out.print("{s}{{", .{if (first) "" else ", "});
            if (tab.name_len > 0) out.print("\"name\": \"{s}\", ", .{tab.name()});
            out.print("\"layout\": ", .{});
            first = false;
            saveNode(root, out);
            out.print("}}", .{});
        }
    }

    /// Publish what is newer here than on the relays, giving a new revision
    /// to what has changed since its last one.
    /// What of a window is shared, as one number (never 0); 0 if it cannot
    /// be told now.
    fn sharedHash(window: *Window) u64 {
        const out = gpa.create(Out) catch return 0;
        defer gpa.destroy(out);
        out.* = .{};
        tabsText(window, out);
        if (out.overflow) return 0;
        var h = std.hash.Wyhash.init(0);
        h.update(window.name());
        h.update(out.buf[0..out.len]);
        return h.final() | 1;
    }

    fn syncTick(server: *Server) void {
        const sync = server.sync orelse return;
        if (!server.sync_ready or server.leaving) return;
        const out = gpa.create(Out) catch return;
        defer gpa.destroy(out);
        var doc: std.ArrayList(u8) = .empty;
        defer doc.deinit(gpa);
        var d_buf: [128]u8 = undefined;
        const now = nowUnix();
        var index_hash = std.hash.Wyhash.init(0);
        index_hash.update(server.ws.name);
        index_hash.update(server.ws.hosts);
        var index: std.ArrayList(u8) = .empty;
        defer index.deinit(gpa);

        for (server.windows.items) |window| {
            if (window.dropped or window.tabs.items.len == 0) continue;
            out.* = .{};
            tabsText(window, out);
            if (out.overflow) continue;
            var h = std.hash.Wyhash.init(0);
            h.update(window.name());
            h.update(out.buf[0..out.len]);
            const hash = h.final() | 1;
            if (window.shared_hash == 0 and window.rev > 0) {
                // As it was when it got that revision, for all we know.
                window.shared_hash = hash;
            } else if (hash != window.shared_hash) {
                window.shared_hash = hash;
                window.rev += 1;
                window.at = @max(now, window.at + 1);
            }

            const d = std.fmt.bufPrint(&d_buf, d_window ++ "{s}", .{window.id()}) catch continue;
            const stamp = [2]u64{ window.rev, window.at };
            if (!newer(stamp, server.seenStamp(d))) continue;
            doc.clearRetainingCapacity();
            doc.print(gpa, "{{\"version\":2,\"id\":\"{s}\",\"name\":\"{s}\",\"revision\":{d},\"updated_at\":{d},\"tabs\":[{s}]}}", .{
                window.id(), window.name(), window.rev, window.at, out.buf[0..out.len],
            }) catch continue;
            sync.put(d, doc.items, window.at);
            server.noteSeen(d, stamp);
        }

        for (server.detached.items, 0..) |record, i| {
            var sm = summary(record);
            if (sm.id_len == 0) continue;
            const d = std.fmt.bufPrint(&d_buf, d_window ++ "{s}", .{sm.id()}) catch continue;
            if (sm.rev == 0) {
                // Closed before the workspace was shared: its first revision.
                sm.rev = 1;
                sm.at = now;
            }
            const stamp = [2]u64{ sm.rev, sm.at };
            if (!newer(stamp, server.seenStamp(d))) continue;
            const text_ = recordText(record, sm.rev, sm.at, true) orelse continue;
            defer gpa.free(text_);
            sync.put(d, text_, sm.at);
            server.noteSeen(d, stamp);
            // (keep the revision it was sent with)
            if (recordText(record, sm.rev, sm.at, false)) |kept| {
                gpa.free(server.detached.items[i]);
                server.detached.items[i] = kept;
            }
        }

        for (server.deleted.items) |del| {
            const d = std.fmt.bufPrint(&d_buf, d_window ++ "{s}", .{del.id}) catch continue;
            if (server.seenStamp(d)[0] == stamp_deleted) continue;
            doc.clearRetainingCapacity();
            doc.print(gpa, "{{\"version\":2,\"id\":\"{s}\",\"deleted\":true,\"updated_at\":{d}}}", .{ del.id, del.at }) catch continue;
            // (not older than the window it replaces, or a relay keeps the window)
            sync.put(d, doc.items, @max(del.at, server.seenStamp(d)[1] + 1));
            server.noteSeen(d, .{ stamp_deleted, del.at });
        }

        // The index: the windows in their order, with their names. (Not
        // which of them are open here: that is this machine's own affair.)
        server.orderFill();
        for (server.order.items) |id| {
            var name_buf: [64]u8 = undefined;
            var name: ?[]const u8 = null;
            for (server.windows.items) |w| {
                if (!w.dropped and w.tabs.items.len > 0 and std.mem.eql(u8, w.id(), id)) name = w.name();
            }
            if (name == null) if (server.findClosed(id)) |i| {
                const sm = summary(server.detached.items[i]);
                @memcpy(name_buf[0..sm.name_len], sm.name());
                name = name_buf[0..sm.name_len];
            };
            // (one the index of another machine names, not yet seen here: left out)
            const known = name orelse continue;
            index_hash.update(id);
            index_hash.update(known);
            index.print(gpa, "{s}{{\"id\":\"{s}\",\"name\":\"{s}\"}}", .{ if (index.items.len > 0) "," else "", id, known }) catch {};
        }

        const ws = &server.ws;
        const hash = index_hash.final() | 1;
        if (ws.hash == 0 and ws.revision > 0) {
            ws.hash = hash;
        } else if (hash != ws.hash) {
            ws.hash = hash;
            ws.revision += 1;
            ws.updated_at = @max(now, ws.updated_at + 1);
        }
        const stamp = [2]u64{ ws.revision, ws.updated_at };
        if (newer(stamp, server.seenStamp(d_index))) {
            doc.clearRetainingCapacity();
            doc.print(gpa, "{{\"version\":2,\"name\":\"{s}\",\"hosts\":{s},\"windows\":[{s}],\"revision\":{d},\"updated_at\":{d}}}", .{
                ws.name, if (ws.hosts.len > 0) ws.hosts else "[]", index.items, ws.revision, ws.updated_at,
            }) catch return;
            sync.put(d_index, doc.items, ws.updated_at);
            server.noteSeen(d_index, stamp);
        }
        server.saveNow();
    }

    /// A closed window's record with this stamp: as the document that is
    /// shared (SHARED), or as the record that is kept here.
    fn recordText(record: []const u8, rev: u64, at: u64, shared: bool) ?[]u8 {
        const parsed = std.json.parseFromSlice(std.json.Value, gpa, record, .{ .allocate = .alloc_always }) catch return null;
        defer parsed.deinit();
        if (parsed.value != .object) return null;
        const o = parsed.value.object;
        const sm = summary(record);
        const tabs = o.get("tabs") orelse return null;
        if (tabs != .array) return null;
        var list: std.ArrayList(u8) = .empty;
        errdefer list.deinit(gpa);
        if (shared) {
            list.print(gpa, "{{\"version\":2,\"id\":\"{s}\",\"name\":\"{s}\",\"revision\":{d},\"updated_at\":{d},\"tabs\":[", .{ sm.id(), sm.name(), rev, at }) catch return null;
            var first = true;
            for (tabs.array.items) |t| {
                if (t != .object) continue;
                const layout_text = std.json.Stringify.valueAlloc(gpa, t.object.get("layout") orelse continue, .{}) catch return null;
                defer gpa.free(layout_text);
                list.print(gpa, "{s}{{", .{if (first) "" else ","}) catch return null;
                if (t.object.get("name")) |nv| if (nv == .string and textOk(nv.string)) {
                    list.print(gpa, "\"name\":\"{s}\",", .{nv.string}) catch return null;
                };
                list.print(gpa, "\"layout\":{s}}}", .{layout_text}) catch return null;
                first = false;
            }
            list.appendSlice(gpa, "]}") catch return null;
        } else {
            const size = recordSize(record);
            const tabs_text = std.json.Stringify.valueAlloc(gpa, tabs, .{}) catch return null;
            defer gpa.free(tabs_text);
            list.print(gpa, "{{\"id\":\"{s}\",\"name\":\"{s}\",\"open\":false,\"revision\":{d},\"updated_at\":{d},\"current_tab\":{d},\"size\":[{d},{d}],\"tabs\":{s}}}", .{
                sm.id(), sm.name(), rev, at, jsonU64(o.get("current_tab")), size[0], size[1], tabs_text,
            }) catch return null;
        }
        return list.toOwnedSlice(gpa) catch null;
    }

    /// Can every pane of these tabs be shown here? (The earlier teleportty
    /// also has web pages as panes.)
    fn tabsOk(tabs: std.json.Value) bool {
        if (tabs != .array or tabs.array.items.len == 0) return false;
        for (tabs.array.items) |t| {
            if (t != .object) return false;
            if (!layoutOk(t.object.get("layout") orelse return false)) return false;
        }
        return true;
    }

    fn layoutOk(v: std.json.Value) bool {
        if (v != .object) return false;
        if (v.object.get("pane")) |p| {
            if (p != .object) return false;
            const host = p.object.get("host") orelse return false;
            const session = p.object.get("session") orelse return false;
            return host == .string and session == .string and hostOk(host.string) and validName(session.string);
        }
        const c = v.object.get("children") orelse return false;
        if (c != .array or c.array.items.len != 2) return false;
        return layoutOk(c.array.items[0]) and layoutOk(c.array.items[1]);
    }

    /// A copy a relay holds of the document with d-tag D. Taken if it is
    /// newer than what is here.
    fn mergeRemote(server: *Server, d: []const u8, json: []const u8) void {
        const parsed = std.json.parseFromSlice(std.json.Value, gpa, json, .{ .allocate = .alloc_always }) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        const o = parsed.value.object;
        if (jsonU64(o.get("version")) != 2) return;
        if (std.mem.eql(u8, d, d_viewed)) return server.mergeViewed(o);
        const stamp = [2]u64{ jsonU64(o.get("revision")), jsonU64(o.get("updated_at")) };

        if (std.mem.eql(u8, d, d_index)) {
            server.noteSeen(d, stamp);
            const ws = &server.ws;
            if (!newer(stamp, .{ ws.revision, ws.updated_at })) return;
            ws.revision = stamp[0];
            ws.updated_at = stamp[1];
            if (o.get("name")) |v| if (v == .string) {
                var name_buf: [64]u8 = undefined;
                const name = gpa.dupe(u8, cleanName(&name_buf, v.string)) catch return;
                if (ws.name.len > 0) gpa.free(ws.name);
                ws.name = name;
            };
            if (o.get("hosts")) |v| if (v == .array) {
                const hosts = std.json.Stringify.valueAlloc(gpa, v, .{}) catch return;
                if (ws.hosts.len > 0) gpa.free(ws.hosts);
                ws.hosts = hosts;
            };
            if (o.get("windows")) |v| if (v == .array) {
                // Its order first; what only this machine knows of, after.
                var old = server.order;
                server.order = .empty;
                for (v.array.items) |w| {
                    if (w != .object) continue;
                    const wid = w.object.get("id") orelse continue;
                    if (wid == .string) server.orderAdd(wid.string);
                }
                for (old.items) |id| {
                    server.orderAdd(id);
                    gpa.free(id);
                }
                old.deinit(gpa);
                server.orderFill();
            };
            // As the index is now, it has this revision. (Which windows
            // exist is told by the windows' own documents.)
            ws.hash = 0;
            for (server.windows.items) |w| server.drawBar(w);
            server.remoteChanged();
            return;
        }

        if (!std.mem.startsWith(u8, d, d_window)) return;
        const id = d[d_window.len..];
        if (!idOk(id)) return;

        if (o.get("deleted")) |del| if (del == .bool and del.bool) {
            server.noteSeen(d, .{ stamp_deleted, stamp[1] });
            if (server.isDeleted(id)) return;
            const copy = gpa.dupe(u8, id) catch return;
            server.deleted.append(gpa, .{ .id = copy, .at = stamp[1] }) catch {
                gpa.free(copy);
                return;
            };
            // Its sessions were ended where it was deleted. A copy that is
            // open here stays until it is closed, but is no part of the
            // workspace any more.
            for (server.windows.items) |w| {
                if (std.mem.eql(u8, w.id(), id)) w.dropped = true;
            }
            if (server.findClosed(id)) |i| gpa.free(server.detached.orderedRemove(i));
            server.remoteChanged();
            return;
        };
        server.noteSeen(d, stamp);
        if (server.isDeleted(id)) return; // deleted here: that is final
        const tabs = o.get("tabs") orelse return;
        if (tabs != .array or tabs.array.items.len == 0) return;

        for (server.windows.items) |window| {
            if (!std.mem.eql(u8, window.id(), id)) continue;
            if (!newer(stamp, .{ window.rev, window.at })) return;
            if (!tabsOk(tabs)) {
                log.err("sharing: window {s} has panes this teleportty cannot show; not updated", .{id});
                return;
            }
            server.applyRemote(window, o);
            return;
        }

        // Not open here: it is (or becomes) a closed window in the list.
        const tabs_text = std.json.Stringify.valueAlloc(gpa, tabs, .{}) catch return;
        defer gpa.free(tabs_text);
        var name_buf: [64]u8 = undefined;
        const name = if (o.get("name")) |v| (if (v == .string) cleanName(&name_buf, v.string) else "") else "";
        const old = server.findClosed(id);
        var size = [2]i32{ 1200, 760 };
        if (old) |i| {
            const sm = summary(server.detached.items[i]);
            if (!newer(stamp, .{ sm.rev, sm.at })) return;
            size = recordSize(server.detached.items[i]);
        }
        const record = std.fmt.allocPrint(gpa, "{{\"id\":\"{s}\",\"name\":\"{s}\",\"open\":false,\"revision\":{d},\"updated_at\":{d},\"size\":[{d},{d}],\"tabs\":{s}}}", .{
            id, name, stamp[0], stamp[1], size[0], size[1], tabs_text,
        }) catch return;
        if (old) |i| {
            gpa.free(server.detached.items[i]);
            server.detached.items[i] = record;
        } else {
            server.detached.append(gpa, record) catch {
                gpa.free(record);
                return;
            };
        }
        server.remoteChanged();
    }

    fn remoteChanged(server: *Server) void {
        server.saveNow();
        if (server.chooser != null) {
            server.chooser.?.sel = 0;
            server.drawChooser();
        }
    }

    fn freeSplits(node: *Node) void {
        switch (node.kind) {
            .leaf => {},
            .split => |s| {
                freeSplits(s.a);
                freeSplits(s.b);
                gpa.destroy(node);
            },
        }
    }

    /// Make the open WINDOW what the document O says (its name, tabs and
    /// splits). Panes that are in both keep their terminal; the others
    /// are detached, their sessions live on.
    fn applyRemote(server: *Server, window: *Window, o: std.json.ObjectMap) void {
        const tabs = o.get("tabs") orelse return;
        if (tabs != .array) return;
        server.drag = null;

        var pool: std.ArrayList(*Pane) = .empty;
        defer pool.deinit(gpa);
        var focused: std.ArrayList(?*Pane) = .empty;
        defer focused.deinit(gpa);
        for (window.tabs.items) |tab| {
            focused.append(gpa, tab.focus) catch {};
            collect(tab.root, &pool);
        }
        // Take the tabs apart; the panes wait in the window's own tree.
        for (pool.items) |pane| pane.tree.node.reparent(window.tree);
        for (window.tabs.items) |tab| {
            if (tab.root) |root| freeSplits(root);
            tab.tree.node.destroy();
            gpa.destroy(tab);
        }
        window.tabs.clearRetainingCapacity();

        for (tabs.array.items, 0..) |tv, i| {
            if (tv != .object) continue;
            const lv = tv.object.get("layout") orelse continue;
            const tab = gpa.create(Tab) catch continue;
            tab.* = .{ .window = window, .tree = window.tree.createSceneTree() catch {
                gpa.destroy(tab);
                continue;
            } };
            tab.root = server.buildNode(tab, lv, null, &pool) catch null;
            const root = tab.root orelse {
                tab.tree.node.destroy();
                gpa.destroy(tab);
                continue;
            };
            tab.focus = firstLeaf(root);
            tab.nameFrom(tv);
            if (i < focused.items.len) if (focused.items[i]) |was| {
                // (it may be one of those left in the pool: only compare)
                var here: std.ArrayList(*Pane) = .empty;
                defer here.deinit(gpa);
                collect(root, &here);
                if (std.mem.indexOfScalar(*Pane, here.items, was) != null) tab.focus = was;
            };
            window.tabs.append(gpa, tab) catch {};
            server.spawnPending(tab.root);
        }

        // What the window no longer has.
        for (pool.items) |pane| {
            if (pane.toplevel) |t| {
                t.pane = null;
                t.scene_tree.node.setEnabled(false);
                t.scene_tree.node.reparent(&server.scene.tree);
                t.xdg_toplevel.sendClose();
                if (server.active == t) server.active = null;
            }
            pane.tree.node.destroy();
            gpa.free(pane.host);
            gpa.free(pane.session);
            gpa.free(pane.app_id);
            gpa.destroy(pane.node);
            gpa.destroy(pane);
        }

        if (o.get("name")) |v| if (v == .string) {
            var name_buf: [64]u8 = undefined;
            const name = cleanName(&name_buf, v.string);
            if (name.len > 0) window.setName(name);
        };
        window.rev = jsonU64(o.get("revision"));
        window.at = jsonU64(o.get("updated_at"));
        // As it is now, it has that revision. (Said at once: a change made
        // here before the next look at it must count as a change.)
        window.shared_hash = sharedHash(window);
        if (window.cur >= window.tabs.items.len) window.cur = window.tabs.items.len -| 1;
        window.bar.node.raiseToTop();
        server.arrange(window);
        if (server.chooser) |c| c.buf.node.raiseToTop();
    }

    /// Started for a workspace of which nothing was here: its first window
    /// takes the place of the window (and the fresh session) made at start.
    fn adoptFirst(server: *Server) void {
        if (server.detached.items.len == 0 or server.windows.items.len != 1) return;
        const window = server.windows.items[0];
        if (window.once) return;
        const record = server.detached.orderedRemove(0);
        defer gpa.free(record);
        const parsed = std.json.parseFromSlice(std.json.Value, gpa, record, .{ .allocate = .alloc_always }) catch return;
        defer parsed.deinit();
        if (parsed.value != .object or !tabsOk(parsed.value.object.get("tabs") orelse return)) return;

        // The session made at start was only there to have something to show.
        var panes: std.ArrayList(*Pane) = .empty;
        defer panes.deinit(gpa);
        server.allPanes(&panes);
        for (panes.items) |pane| {
            if (pane.fresh and pane.isLocal()) endSession(pane.host, pane.session);
        }
        if (parsed.value.object.get("id")) |v| if (v == .string) window.setId(v.string);
        server.applyRemote(window, parsed.value.object);
    }

    // ------------------------------------------------------------ last viewed
    //
    // When each session was last looked at: the last time its pane had the
    // keyboard, here or on another device of the workspace. It is this
    // program's own record (the session tool is neither asked nor told),
    // kept in the state file, and shared as one document of which every
    // device keeps the later time of each session.

    const Viewed = struct {
        at: u64,
        /// What the newest document on the relays says of it (0: nothing).
        there: u64 = 0,
    };
    /// No more sessions than this are remembered, and none for longer.
    const viewed_max = 300;
    const viewed_keep = 400 * 24 * 60 * 60;

    fn viewedKey(buf: []u8, host: []const u8, session: []const u8) ?[]const u8 {
        return std.fmt.bufPrint(buf, "{s}/{s}", .{ if (isLocalHost(host)) hostname else host, session }) catch null;
    }

    fn viewedKeyOk(key: []const u8) bool {
        const cut = std.mem.indexOfScalar(u8, key, '/') orelse return false;
        return hostOk(key[0..cut]) and validName(key[cut + 1 ..]);
    }

    /// The time SESSION on HOST was last looked at (0: not known).
    fn viewedOf(server: *Server, host: []const u8, session: []const u8) u64 {
        var buf: [160]u8 = undefined;
        const key = viewedKey(&buf, host, session) orelse return 0;
        return if (server.viewed.get(key)) |v| v.at else 0;
    }

    /// KEY was looked at at AT, if that is news.
    fn viewedPut(server: *Server, key: []const u8, at: u64) ?*Viewed {
        if (at == 0) return null;
        if (server.viewed.getPtr(key)) |v| {
            if (at > v.at) v.at = at;
            return v;
        }
        const copy = gpa.dupe(u8, key) catch return null;
        server.viewed.put(gpa, copy, .{ .at = at }) catch {
            gpa.free(copy);
            return null;
        };
        return server.viewed.getPtr(key);
    }

    /// PANE is being looked at, or was until now.
    fn noteViewed(server: *Server, pane: *Pane) void {
        if (pane.once) return;
        var buf: [160]u8 = undefined;
        const key = viewedKey(&buf, pane.host, pane.session) orelse return;
        _ = server.viewedPut(key, nowUnix());
        // Not at every change of tab: the file and the relays hear of it
        // within the minute.
        server.viewedSoon(60);
    }

    /// The pane that has the keyboard, at a moment worth recording.
    fn viewedNow(server: *Server) void {
        const t = server.active orelse return;
        const pane = t.pane orelse return;
        if (pane.once) return;
        var buf: [160]u8 = undefined;
        const key = viewedKey(&buf, pane.host, pane.session) orelse return;
        _ = server.viewedPut(key, nowUnix());
    }

    fn viewedSoon(server: *Server, seconds: u64) void {
        const now = nowUnix();
        if (server.viewed_due != 0 and server.viewed_due <= now + seconds) return;
        const timer = server.viewed_timer orelse return;
        timer.timerUpdate(@intCast(seconds * 1000)) catch return;
        server.viewed_due = now + seconds;
    }

    fn viewedTimer(server: *Server) c_int {
        server.viewed_due = 0;
        if (server.leaving) return 0;
        // A pane that keeps the keyboard is looked at all the while.
        if (server.active) |t| if (t.pane != null) {
            server.viewedNow();
            server.viewedSoon(300);
        };
        server.viewedTrim();
        server.viewedPublish();
        server.saveNow();
        return 0;
    }

    /// Drop what is too old, and the oldest of what is too many.
    fn viewedTrim(server: *Server) void {
        const now = nowUnix();
        var cut: u64 = now -| viewed_keep;
        if (server.viewed.count() > viewed_max) {
            var times: std.ArrayList(u64) = .empty;
            defer times.deinit(gpa);
            var vi = server.viewed.valueIterator();
            while (vi.next()) |v| times.append(gpa, v.at) catch return;
            std.mem.sort(u64, times.items, {}, std.sort.desc(u64));
            cut = @max(cut, times.items[viewed_max - 1]);
        }
        var gone: std.ArrayList([]const u8) = .empty;
        defer gone.deinit(gpa);
        var it = server.viewed.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.at < cut) gone.append(gpa, e.key_ptr.*) catch return;
        }
        for (gone.items) |key| {
            if (server.viewed.fetchRemove(key)) |kv| gpa.free(kv.key);
        }
    }

    /// Tell the relays, if something here is later than what they hold.
    fn viewedPublish(server: *Server) void {
        const sync = server.sync orelse return;
        if (!server.sync_ready or server.leaving) return;
        var later = false;
        var vi = server.viewed.valueIterator();
        while (vi.next()) |v| {
            if (v.at > v.there) later = true;
        }
        if (!later) return;

        const at = @max(nowUnix(), server.viewed_at + 1);
        var doc: std.ArrayList(u8) = .empty;
        defer doc.deinit(gpa);
        doc.print(gpa, "{{\"version\":2,\"updated_at\":{d},\"viewed\":{{", .{at}) catch return;
        var it = server.viewed.iterator();
        var n: usize = 0;
        while (it.next()) |e| : (n += 1) {
            doc.print(gpa, "{s}\"{s}\":{d}", .{ if (n > 0) "," else "", e.key_ptr.*, e.value_ptr.at }) catch return;
        }
        doc.appendSlice(gpa, "}}") catch return;
        sync.put(d_viewed, doc.items, at);
        server.viewed_at = at;
        vi = server.viewed.valueIterator();
        while (vi.next()) |v| v.there = v.at;
    }

    /// A copy a relay holds of that document: the later time of each
    /// session is kept. If it is the newest copy, it is what the relays
    /// hold now, and what it lacks is told to them again.
    fn mergeViewed(server: *Server, o: std.json.ObjectMap) void {
        const map = o.get("viewed") orelse return;
        if (map != .object) return;
        const now = nowUnix();
        const at = jsonU64(o.get("updated_at"));
        const newest = at > server.viewed_at;
        if (newest) {
            server.viewed_at = at;
            var vi = server.viewed.valueIterator();
            while (vi.next()) |v| v.there = 0;
        }
        var changed = false;
        var it = map.object.iterator();
        while (it.next()) |e| {
            const t = jsonU64(e.value_ptr.*);
            // (a clock that runs ahead must not win for ever)
            if (t == 0 or t > now + 600 or now -| t > viewed_keep) continue;
            if (!viewedKeyOk(e.key_ptr.*)) continue;
            const before = if (server.viewed.get(e.key_ptr.*)) |v| v.at else 0;
            const v = server.viewedPut(e.key_ptr.*, t) orelse continue;
            if (newest) v.there = t;
            if (v.at != before) changed = true;
        }
        server.viewedTrim();
        var vi = server.viewed.valueIterator();
        while (vi.next()) |v| {
            if (v.at > v.there) {
                server.viewedSoon(60);
                break;
            }
        }
        if (changed) server.saveNow();
    }

    /// The latest time any session of a closed window was looked at.
    fn viewedRecord(server: *Server, record: []const u8) u64 {
        const parsed = std.json.parseFromSlice(std.json.Value, gpa, record, .{ .allocate = .alloc_always }) catch return 0;
        defer parsed.deinit();
        if (parsed.value != .object) return 0;
        const tabs = parsed.value.object.get("tabs") orelse return 0;
        if (tabs != .array) return 0;
        var at: u64 = 0;
        for (tabs.array.items) |t| {
            if (t == .object) if (t.object.get("layout")) |l| server.viewedNode(l, &at);
        }
        return at;
    }

    fn viewedNode(server: *Server, v: std.json.Value, at: *u64) void {
        if (v != .object) return;
        if (v.object.get("pane")) |p| {
            if (p != .object) return;
            const session = p.object.get("session") orelse return;
            const host = p.object.get("host") orelse return;
            if (session != .string or host != .string) return;
            at.* = @max(at.*, server.viewedOf(host.string, session.string));
        } else if (v.object.get("children")) |c| {
            if (c == .array) for (c.array.items) |child| server.viewedNode(child, at);
        }
    }

    // ------------------------------------------------------------ palette
    //
    // The palette is a program in a terminal of its own (`teleportty
    // palette`, see palette.zig): what it shows, how it is typed into and
    // what it offers are its business. It learns what there is with
    // `palette-data` and says what it wants as any `teleportty-wl msg` does.
    // Here is only where it is put, and that it has the keyboard meanwhile.

    fn openPalette(server: *Server, window: *Window, start: ?[]const u8) void {
        if (server.palette != null or !server.foot_ready) return;
        server.closeChooser();
        server.calloutDrop();
        const tree = window.tree.createSceneTree() catch return;
        const shade = tree.createSceneRect(0, 0, &.{ 0, 0, 0, 0.42 }) catch return tree.node.destroy();
        const frame = tree.createSceneRect(0, 0, &mix(look.divider, look.fg_dim, 0.35).floats(1)) catch return tree.node.destroy();
        const back = tree.createSceneRect(0, 0, &look.bar.floats(1)) catch return tree.node.destroy();
        server.palette = .{ .window = window, .tree = tree, .shade = shade, .frame = frame, .back = back, .asked_at = nowMs() };
        server.placePalette();
        server.drawBar(window);

        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var argv: std.ArrayList([]const u8) = .empty;
        argv.appendSlice(a, &.{ "footclient", "-s", server.foot_socket, "-a", palette_app_id, "-T", "teleportty" }) catch return;
        footOptions(a, &argv) catch return;
        // The palette is a part of ours, not a terminal of the user's: the
        // colours of the tab bar (opaque, in either of foot's two themes),
        // and room around the text.
        const bar = look.bar;
        const fg = look.fg;
        for ([_][]const u8{ "dark", "light" }) |th| {
            argv.appendSlice(a, &.{
                "-o", std.fmt.allocPrint(a, "colors-{s}.background={x:0>2}{x:0>2}{x:0>2}", .{ th, bar.r, bar.g, bar.b }) catch return,
                "-o", std.fmt.allocPrint(a, "colors-{s}.foreground={x:0>2}{x:0>2}{x:0>2}", .{ th, fg.r, fg.g, fg.b }) catch return,
                "-o", std.fmt.allocPrint(a, "colors-{s}.alpha=1.0", .{th}) catch return,
            }) catch return;
        }
        argv.appendSlice(a, &.{
            "-o", "pad=18x14",
            // (the palette copies with OSC 52, and asks for the primary
            // selection with it on a middle click)
            "-o", "security.osc52=enabled",
            self_exe, "palette",
        }) catch return;
        if (start) |st| argv.append(a, st) catch return;
        spawn(argv.items);
    }

    fn placePalette(server: *Server) void {
        const p = &(server.palette orelse return);
        const window = p.window;
        const room = window.height - bar_height;
        const w = @max(160, @min(780, window.width - 48));
        const h = @max(100, @min(470, room - 56));
        const x = @divTrunc(window.width - w, 2);
        const y = bar_height + @max(8, @min(72, @divTrunc(room - h, 3)));
        p.shade.setSize(window.width, window.height);
        p.frame.setSize(w + 2, h + 2);
        p.frame.node.setPosition(x - 1, y - 1);
        p.back.setSize(w, h);
        p.back.node.setPosition(x, y);
        if (p.toplevel) |t| {
            t.scene_tree.node.setPosition(x, y);
            if ((p.box.width != w or p.box.height != h) and t.xdg_toplevel.base.initialized) _ = t.xdg_toplevel.setSize(w, h);
        }
        p.box = .{ .x = x, .y = y, .width = w, .height = h };
        p.tree.node.raiseToTop();
    }

    /// Send a terminal away that has no place here any more.
    fn dismiss(server: *Server, t: *Toplevel) void {
        t.overlay = false;
        t.scene_tree.node.setEnabled(false);
        t.scene_tree.node.reparent(&server.scene.tree);
        t.xdg_toplevel.sendClose();
    }

    fn closePalette(server: *Server) void {
        const p = server.palette orelse return;
        server.palette = null;
        if (p.toplevel) |t| server.dismiss(t);
        p.tree.node.destroy();
        server.drawBar(p.window);
        server.syncFocus();
        // The list is gone and nothing was chosen for this window: it goes.
        if (p.window.listing and !server.leaving) {
            _ = server.wl_server.getEventLoop().addIdle(*Server, sweepLists, server) catch {};
        }
    }

    // ------------------------------------------------------------ the list at start
    //
    // A start shows the windows of the workspace before any of them: a
    // window that is none of them (`listing`), with the palette in it,
    // opened as that list. What is chosen there fills this very window; if
    // nothing is, the window goes when the list does.

    fn listingWindow(server: *Server) ?*Window {
        if (server.current) |w| if (w.listing) return w;
        for (server.windows.items) |w| if (w.listing) return w;
        return null;
    }

    fn showList(server: *Server, window: *Window) void {
        if (!server.foot_ready) return;
        if (server.palette != null) server.closePalette();
        server.current = window;
        server.openPalette(window, "@windows");
    }

    fn sweepLists(server: *Server) void {
        while (!server.leaving) {
            const w = for (server.windows.items) |w| {
                const busy = if (server.palette) |p| p.window == w else false;
                if (w.listing and !busy) break w;
            } else return;
            w.listing = false; // (once)
            w.wlr_output.destroy();
        }
    }

    /// The window of the list becomes a window of the workspace.
    fn claim(server: *Server, window: *Window, name: []const u8) void {
        window.listing = false;
        window.dropped = false;
        if (name.len > 0) window.setName(name) else if (window.name_len == 0) server.nameAnew(window);
    }

    fn setPendingName(server: *Server, name: []const u8) void {
        const n = @min(name.len, server.pending_name.len);
        @memcpy(server.pending_name[0..n], name[0..n]);
        server.pending_name_len = n;
    }

    /// A new window of the workspace, with one session on this machine.
    /// NAME may be empty ("window N").
    fn newWindow(server: *Server, name: []const u8) void {
        server.pending_once = false;
        if (server.listingWindow()) |w| {
            server.claim(w, name);
            server.newTab(w, hostname, null) catch |err| log.err("new window: {}", .{err});
            server.arrange(w);
            server.saveNow();
            return;
        }
        server.setPendingName(name);
        server.createOutput();
        server.pending_name_len = 0;
    }

    /// A one-time window: one terminal on this machine with no session
    /// behind it. NAME may be empty (it has none then). Asked for where the
    /// list of windows is shown, it is that window, as any other choice.
    fn newOnceWindow(server: *Server, name: []const u8) bool {
        if (server.listingWindow()) |w| {
            // (it stays `dropped`: none of the workspace's)
            w.listing = false;
            w.once = true;
            w.setName(name);
            server.newTab(w, hostname, null) catch |err| log.err("new one-time window: {}", .{err});
            server.current = w;
            server.arrange(w);
            return true;
        }
        const before = server.windows.items.len;
        server.setPendingName(name);
        server.pending_once = true;
        server.createOutput();
        server.pending_once = false;
        server.pending_name_len = 0;
        return server.windows.items.len > before;
    }

    /// How many terminals of one-time windows there are: what a quit or a
    /// restart would end.
    fn onceCount(server: *Server) usize {
        var n: usize = 0;
        for (server.windows.items) |w| {
            if (!w.once) continue;
            var panes: std.ArrayList(*Pane) = .empty;
            defer panes.deinit(gpa);
            for (w.tabs.items) |tab| collect(tab.root, &panes);
            n += panes.items.len;
        }
        return n;
    }

    /// Before a quit or a restart that would end one-time terminals: ask
    /// (the palette, at that question). False: nothing to ask, go on.
    fn askFirst(server: *Server, what: []const u8) bool {
        if (server.onceCount() == 0 or !server.foot_ready) return false;
        if (server.palette != null) server.closePalette();
        var w = server.current orelse return false;
        if (w.listing) w = for (server.windows.items) |x| {
            if (x.once) break x;
        } else return false;
        server.raise(w);
        server.openPalette(w, what);
        return true;
    }

    /// Whether some pane of an open window is of this session.
    fn isShown(server: *Server, host: []const u8, session: []const u8) bool {
        for (server.windows.items) |w| {
            for (w.tabs.items) |tab| {
                var panes: std.ArrayList(*Pane) = .empty;
                defer panes.deinit(gpa);
                collect(tab.root, &panes);
                for (panes.items) |pane| {
                    if (std.mem.eql(u8, pane.host, host) and std.mem.eql(u8, pane.session, session)) return true;
                }
            }
        }
        return false;
    }

    /// The sessions of this machine named in NAMES (those no window has) go,
    /// a tab each, to the window "orphans": the open one, else the closed one
    /// opened, else a new one.
    fn openOrphans(server: *Server, names: []const u8) void {
        for (server.windows.items) |w| {
            if (w.listing or w.once or !std.mem.eql(u8, w.name(), "orphans")) continue;
            server.tabsOf(w, names);
            server.raise(w);
            server.arrange(w);
            return server.saveNow();
        }
        if (server.findClosed("orphans")) |i| {
            server.openClosed(i);
            const w = server.current orelse return;
            if (w.listing or !std.mem.eql(u8, w.name(), "orphans")) return;
            server.tabsOf(w, names);
            server.arrange(w);
            return server.saveNow();
        }
        if (server.listingWindow()) |w| {
            server.claim(w, "orphans");
            server.tabsOf(w, names);
            if (w.tabs.items.len == 0) server.newTab(w, hostname, null) catch |err| log.err("orphans: {}", .{err});
            server.arrange(w);
            server.saveNow();
            return;
        }
        server.setPendingName("orphans");
        server.pending_sessions = names;
        server.createOutput();
        server.pending_name_len = 0;
        server.pending_sessions = "";
    }

    /// The relays have told what the workspace holds (it was not here before).
    fn listReady(server: *Server) void {
        const w = server.listingWindow() orelse return;
        server.current = w;
        if (server.want_window) |name| if (server.findClosed(name)) |i| return server.openClosed(i);
        if (server.detached.items.len == 0) return server.newWindow(server.want_window orelse "");
        server.showList(w);
    }

    /// Bring the open window W forward, as far as the desktop lets us.
    fn raise(server: *Server, w: *Window) void {
        if (server.host_scale) |hs| {
            if (w.wlr_output.isWl()) hostscale.attention(hs, w.wlr_output.wlGetSurface());
        }
        server.current = w;
        server.syncFocus();
    }

    /// The palette's surface under the cursor.
    fn paletteAt(server: *Server, p: Palette) ?struct { surface: *wlr.Surface, sx: f64, sy: f64 } {
        const t = p.toplevel orelse return null;
        if (!t.mapped) return null;
        const px = server.cursor.x - @as(f64, @floatFromInt(p.window.x + p.box.x));
        const py = server.cursor.y - @as(f64, @floatFromInt(p.window.y + p.box.y));
        var sx: f64 = 0;
        var sy: f64 = 0;
        const surface = t.xdg_toplevel.base.surfaceAt(px, py, &sx, &sy) orelse return null;
        return .{ .surface = surface, .sx = sx, .sy = sy };
    }

    /// What the palette needs to know, a line a thing, fields apart by tabs.
    fn paletteData(server: *Server, out: *Out) void {
        const hex = struct {
            fn f(c: Rgb) [6]u8 {
                var b: [6]u8 = undefined;
                _ = std.fmt.bufPrint(&b, "{x:0>2}{x:0>2}{x:0>2}", .{ c.r, c.g, c.b }) catch {};
                return b;
            }
        }.f;
        out.print("host\t{s}\n", .{hostname});
        out.print("colors\t{s}\t{s}\t{s}\t{s}\t{s}\t{s}\n", .{ hex(look.fg), hex(look.fg_dim), hex(look.accent), hex(look.tab_active), hex(look.bell), hex(look.divider) });
        out.print("shared\t{s}\n", .{if (server.ws.shared) "yes" else "no"});
        out.print("workspace\t{s}\n", .{server.ws.name});
        out.print("sessions\t{s}\n", .{cfg.session_list});
        out.print("now\t{d}\n", .{nowUnix()});
        out.print("once\t{d}\n", .{server.onceCount()});
        {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            for (server.machines(arena.allocator())) |h| out.print("machine\t{s}\n", .{h});
        }
        if (server.update_state != .none) out.print("update\t{s}\t{s}\n", .{ @tagName(server.update_state), server.update_version[0..server.update_version_len] });
        server.orderFill();
        for (bindings.items) |b| {
            var a_buf: [32]u8 = undefined;
            var k_buf: [96]u8 = undefined;
            out.print("key\t{s}\t{s}\n", .{ actionText(&a_buf, b.action), keyText(&k_buf, b) });
        }
        for (server.windows.items) |w| {
            var w_at: u64 = 0;
            {
                var panes: std.ArrayList(*Pane) = .empty;
                defer panes.deinit(gpa);
                for (w.tabs.items) |tab| collect(tab.root, &panes);
                for (panes.items) |pane| w_at = @max(w_at, server.viewedOf(pane.host, pane.session));
            }
            out.print("window\topen\t{s}\t{s}\t{s}\t{d}\t{s}\n", .{ w.id(), w.name(), if (server.current == w) "current" else "", w_at, if (w.once) "once" else "" });
            for (w.tabs.items, 0..) |tab, ti| {
                var panes: std.ArrayList(*Pane) = .empty;
                defer panes.deinit(gpa);
                collect(tab.root, &panes);
                for (panes.items) |pane| {
                    var title_buf: [200]u8 = undefined;
                    var title: []u8 = title_buf[0..0];
                    if (pane.toplevel) |t| if (t.xdg_toplevel.title) |tt| {
                        const src = std.mem.span(tt);
                        const n = @min(src.len, title_buf.len);
                        @memcpy(title_buf[0..n], src[0..n]);
                        title = title_buf[0..n];
                        for (title) |*ch| {
                            if (ch.* < 0x20 or ch.* == 0x7f) ch.* = ' ';
                        }
                    };
                    out.print("pane\t{s}\t{s}\t{s}\t{s}\t{d}\t{s}\t{s}\t{s}\t{d}\t{s}\n", .{
                        pane.host,                         pane.session,                                                          title, w.name(), ti + 1,
                        if (pane.status.urgency() != 0) @tagName(pane.status.state) else if (pane.bell) "bell" else "", if (server.current == w and w.cur == ti and tab.focus == pane) "here" else "", w.id(),
                        server.viewedOf(pane.host, pane.session),
                        if (pane.status.urgency() != 0) pane.status.text() else "",
                    });
                }
            }
        }
        for (server.detached.items) |r| {
            const sm = summary(r);
            out.print("window\tclosed\t{s}\t{s}\t{s}\t{d}\n", .{ sm.id(), sm.name(), sm.sessions(), server.viewedRecord(r) });
        }
    }

    /// Show the pane of SESSION on HOST, wherever it is; a new tab if nowhere.
    fn goTo(server: *Server, host: []const u8, session: []const u8) bool {
        for (server.windows.items) |w| {
            for (w.tabs.items, 0..) |tab, ti| {
                var panes: std.ArrayList(*Pane) = .empty;
                defer panes.deinit(gpa);
                collect(tab.root, &panes);
                for (panes.items) |pane| {
                    if (!std.mem.eql(u8, pane.host, host) or !std.mem.eql(u8, pane.session, session)) continue;
                    if (tab.focus != pane) tab.zoom = false;
                    tab.focus = pane;
                    w.cur = ti;
                    if (server.current != w) {
                        // Another window of the desktop: ask it to bring it forward.
                        if (server.host_scale) |hs| {
                            if (w.wlr_output.isWl()) hostscale.attention(hs, w.wlr_output.wlGetSurface());
                        }
                        server.current = w;
                    }
                    server.arrange(w);
                    return true;
                }
            }
        }
        if (!validName(session)) return false;
        const window = server.current orelse return false;
        server.newTab(window, host, session) catch return false;
        server.arrange(window);
        return true;
    }

    // ------------------------------------------------------------ window list

    const row_height = 30;

    fn openChooser(server: *Server, window: *Window) void {
        const buf = window.tree.createSceneBuffer(null) catch return;
        server.chooser = .{ .window = window, .buf = buf, .sel = 0 };
        server.drawChooser();
    }

    fn closeChooser(server: *Server) void {
        const c = server.chooser orelse return;
        server.chooser = null;
        c.buf.node.destroy();
    }

    fn drawChooser(server: *Server) void {
        const c = server.chooser orelse return;
        const font = server.font orelse return;
        const window = c.window;
        const scale = server.scale;
        const px = struct {
            fn f(v: i32, s: f32) i32 {
                return @intFromFloat(@round(@as(f32, @floatFromInt(v)) * s));
            }
        }.f;
        const n: i32 = @intCast(server.detached.items.len);
        const w = @max(200, @min(560, window.width - 40));
        const h = row_height * (1 + @max(1, n)) + 2;
        const cw = px(w, scale);
        const ch = px(h, scale);
        const canvas = text.Canvas.create(cw, ch) catch return;
        defer canvas.drop();
        const b = px(1, scale);
        const rh = px(row_height, scale);
        const pad = px(12, scale);
        canvas.fill(0, 0, cw, ch, look.divider);
        canvas.fill(b, b, cw - 2 * b, ch - 2 * b, look.bar);
        _ = canvas.text(font, "Closed windows  (Up/Down choose / Enter open / Esc cancel)", pad, b, rh, cw - pad, look.fg_dim);
        if (n == 0) {
            _ = canvas.text(font, "No closed windows", pad, b + rh, rh, cw - pad, look.fg_dim);
        }
        for (server.detached.items, 0..) |r, i| {
            const y = b + rh * @as(i32, @intCast(i + 1));
            const sm = summary(r);
            if (i == c.sel) {
                canvas.fill(b, y, cw - 2 * b, rh, look.tab_active);
                canvas.fill(b, y, px(3, scale), rh, look.accent);
            }
            const pen = canvas.text(font, sm.name(), pad, y, rh, cw - pad, look.fg);
            _ = canvas.text(font, sm.sessions(), pen + pad, y, rh, cw - pad, look.fg_dim);
        }
        c.buf.setBuffer(&canvas.base);
        c.buf.setDestSize(w, h);
        c.buf.node.setPosition(@divTrunc(window.width - w, 2), bar_height + 40);
        c.buf.node.raiseToTop();
    }

    /// A key while the list is shown. Every key is the list's.
    fn chooserKey(server: *Server, key: xkb.Keysym) void {
        const c = &(server.chooser orelse return);
        const n = server.detached.items.len;
        if (key == sym("Escape") or key == sym("q")) return server.closeChooser();
        if (key == sym("Return") or key == sym("KP_Enter")) {
            const sel = c.sel;
            server.closeChooser();
            if (sel < n) server.openClosed(sel);
            return;
        }
        if (n == 0) return;
        if (key == sym("Down") or key == sym("j")) c.sel = (c.sel + 1) % n;
        if (key == sym("Up") or key == sym("k")) c.sel = (c.sel + n - 1) % n;
        server.drawChooser();
    }

    /// Rebuild the tabs a window had when it was last left.
    fn restore(server: *Server, window: *Window, root: std.json.ObjectMap) void {
        if (root.get("id")) |v| if (v == .string) window.setId(v.string);
        if (root.get("name")) |v| if (v == .string) {
            var name_buf: [64]u8 = undefined;
            window.setName(cleanName(&name_buf, v.string));
        };
        window.rev = jsonU64(root.get("revision"));
        window.at = jsonU64(root.get("updated_at"));
        const tabs = root.get("tabs") orelse return;
        if (tabs != .array) return;

        for (tabs.array.items) |tv| {
            if (tv != .object) continue;
            const lv = tv.object.get("layout") orelse continue;
            const tab = gpa.create(Tab) catch return;
            tab.* = .{ .window = window, .tree = window.tree.createSceneTree() catch {
                gpa.destroy(tab);
                return;
            } };
            tab.root = server.restoreNode(tab, lv, null) catch null;
            if (tab.root == null) {
                tab.tree.node.destroy();
                gpa.destroy(tab);
                continue;
            }
            var panes: std.ArrayList(*Pane) = .empty;
            defer panes.deinit(gpa);
            collect(tab.root, &panes);
            var focus: usize = 0;
            if (tv.object.get("focus")) |f| {
                if (f == .integer and f.integer >= 0 and f.integer < panes.items.len) focus = @intCast(f.integer);
            }
            tab.focus = panes.items[focus];
            tab.nameFrom(tv);
            window.tabs.append(gpa, tab) catch return;
            server.spawnPending(tab.root);
        }
        if (root.get("current_tab")) |c| {
            if (c == .integer and c.integer >= 0 and c.integer < window.tabs.items.len) window.cur = @intCast(c.integer);
        }
        if (window.rev > 0) window.shared_hash = sharedHash(window);
    }

    fn restoreNode(server: *Server, tab: *Tab, v: std.json.Value, parent: ?*Node) !*Node {
        return server.buildNode(tab, v, parent, null);
    }

    /// As restoreNode; a pane that is in POOL (same machine, same session)
    /// is taken from there with its terminal, instead of started anew.
    fn buildNode(server: *Server, tab: *Tab, v: std.json.Value, parent: ?*Node, pool: ?*std.ArrayList(*Pane)) !*Node {
        if (v != .object) return error.BadLayout;
        if (v.object.get("pane")) |pv| {
            if (pv != .object) return error.BadLayout;
            const host = pv.object.get("host") orelse return error.BadLayout;
            const session = pv.object.get("session") orelse return error.BadLayout;
            if (host != .string or session != .string) return error.BadLayout;
            if (!hostOk(host.string) or !validName(session.string)) return error.BadLayout;
            if (pool) |list| for (list.items, 0..) |old, i| {
                if (!std.mem.eql(u8, old.host, host.string) or !std.mem.eql(u8, old.session, session.string)) continue;
                _ = list.swapRemove(i);
                old.tab = tab;
                old.tree.node.reparent(tab.tree);
                old.node.parent = parent;
                return old.node;
            };
            const pane = try server.createPane(tab, host.string, session.string);
            pane.node.parent = parent;
            return pane.node;
        }
        const dv = v.object.get("split") orelse return error.BadLayout;
        const cv = v.object.get("children") orelse return error.BadLayout;
        if (dv != .string or cv != .array or cv.array.items.len != 2) return error.BadLayout;
        var ratio: f32 = 0.5;
        if (v.object.get("ratio")) |rv| {
            if (rv == .float) ratio = @floatCast(rv.float);
            if (rv == .integer) ratio = @floatFromInt(rv.integer);
        }
        const node = try gpa.create(Node);
        const a = try server.buildNode(tab, cv.array.items[0], node, pool);
        const b = try server.buildNode(tab, cv.array.items[1], node, pool);
        node.* = .{ .parent = parent, .kind = .{ .split = .{
            .dir = if (std.mem.eql(u8, dv.string, "vertical")) .down else .right,
            .ratio = std.math.clamp(ratio, 0.05, 0.95),
            .a = a,
            .b = b,
        } } };
        return node;
    }

    fn saveWindow(window: *Window, out: *Out, open: bool) void {
        const w = if (window.host != null) window.logical_w else window.width;
        const h = if (window.host != null) window.logical_h else window.height;
        out.print("{{\"id\": \"{s}\", \"name\": \"{s}\", \"open\": {}, \"revision\": {d}, \"updated_at\": {d}, \"current_tab\": {d}, \"size\": [{d}, {d}], \"tabs\": [", .{ window.id(), window.name(), open, window.rev, window.at, window.cur, w, h });
        var first = true;
        for (window.tabs.items) |tab| {
            const root = tab.root orelse continue;
            var panes: std.ArrayList(*Pane) = .empty;
            defer panes.deinit(gpa);
            collect(root, &panes);
            const focus = if (tab.focus) |f| std.mem.indexOfScalar(*Pane, panes.items, f) orelse 0 else 0;
            out.print("{s}\n   {{\"focus\": {d}, ", .{ if (first) "" else ",", focus });
            if (tab.name_len > 0) out.print("\"name\": \"{s}\", ", .{tab.name()});
            out.print("\"layout\": ", .{});
            first = false;
            saveNode(root, out);
            out.print("}}", .{});
        }
        out.print("\n  ]}}", .{});
    }

    /// Write the layout if it differs from what is on disk.
    fn saveNow(server: *Server) void {
        if (server.state_path.len == 0) return;
        const out = gpa.create(Out) catch return;
        defer gpa.destroy(out);
        out.* = .{};

        out.print("{{\n \"version\": 3,\n", .{});
        if (!server.ws.has_uuid and (server.ws.name.len > 0 or server.ws.hosts.len > 2)) {
            out.print(" \"workspace\": {{\"name\": \"{s}\", \"hosts\": {s}}},\n", .{ server.ws.name, if (server.ws.hosts.len > 0) server.ws.hosts else "[]" });
        }
        if (server.ws.has_uuid) {
            out.print(" \"workspace\": {{\"uuid\": \"{s}\", \"shared\": {}, \"name\": \"{s}\", \"revision\": {d}, \"updated_at\": {d}, \"hosts\": {s}, \"order\": [", .{
                server.ws.uuid,                                     server.ws.shared,     server.ws.name,
                server.ws.revision,                                 server.ws.updated_at, if (server.ws.hosts.len > 0) server.ws.hosts else "[]",
            });
            for (server.order.items, 0..) |id, i| out.print("{s}\"{s}\"", .{ if (i > 0) ", " else "", id });
            out.print("]}},\n", .{});
            out.print(" \"deleted\": {{", .{});
            for (server.deleted.items, 0..) |del, i| out.print("{s}\"{s}\": {d}", .{ if (i > 0) ", " else "", del.id, del.at });
            out.print("}},\n", .{});
        }
        if (server.viewed.count() > 0) {
            out.print(" \"viewed\": {{", .{});
            var vi = server.viewed.iterator();
            var n: usize = 0;
            while (vi.next()) |e| : (n += 1) out.print("{s}\"{s}\": {d}", .{ if (n > 0) ", " else "", e.key_ptr.*, e.value_ptr.at });
            out.print("}},\n", .{});
        }
        out.print(" \"windows\": [", .{});
        var first = true;
        for (server.windows.items) |window| {
            if (window.tabs.items.len == 0 or window.dropped) continue;
            out.print("{s}\n  ", .{if (first) "" else ","});
            first = false;
            saveWindow(window, out, true);
        }
        for (server.detached.items) |text_| {
            out.print("{s}\n  {s}", .{ if (first) "" else ",", text_ });
            first = false;
        }
        out.print("\n ]\n}}\n", .{});
        if (out.overflow) return;

        const data = out.buf[0..out.len];
        if (std.mem.eql(u8, data, server.last_saved)) return;

        var tmp_buf: [600]u8 = undefined;
        const tmp = std.fmt.bufPrintSentinel(&tmp_buf, "{s}.tmp", .{server.state_path}, 0) catch return;
        const fd = std.c.open(tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, @as(std.c.mode_t, 0o600));
        if (fd < 0) return;
        const ok = std.c.write(fd, data.ptr, data.len) == @as(isize, @intCast(data.len));
        _ = std.c.close(fd);
        if (!ok or std.c.rename(tmp, server.state_path) != 0) {
            log.err("could not write {s}", .{server.state_path});
            return;
        }
        if (server.last_saved.len > 0) gpa.free(server.last_saved);
        server.last_saved = gpa.dupe(u8, data) catch &.{};
    }

    fn saveNode(node: *Node, out: *Out) void {
        switch (node.kind) {
            .leaf => |p| out.print(
                "{{\"pane\": {{\"type\": \"terminal\", \"host\": \"{s}\", \"session\": \"{s}\"}}}}",
                .{ p.host, p.session },
            ),
            .split => |s| {
                out.print("{{\"split\": \"{s}\", \"ratio\": {d:.4}, \"children\": [", .{
                    if (s.dir == .right) "horizontal" else "vertical", s.ratio,
                });
                saveNode(s.a, out);
                out.print(", ", .{});
                saveNode(s.b, out);
                out.print("]}}", .{});
            },
        }
    }

    // ------------------------------------------------------------ shell

    fn newXdgToplevel(listener: *wl.Listener(*wlr.XdgToplevel), xdg_toplevel: *wlr.XdgToplevel) void {
        const server: *Server = @fieldParentPtr("new_xdg_toplevel", listener);
        const xdg_surface = xdg_toplevel.base;

        const toplevel = gpa.create(Toplevel) catch return;
        toplevel.* = .{
            .server = server,
            .xdg_toplevel = xdg_toplevel,
            .scene_tree = server.scene.tree.createSceneXdgSurface(xdg_surface) catch {
                gpa.destroy(toplevel);
                return;
            },
        };
        toplevel.scene_tree.node.setEnabled(false);
        xdg_surface.data = toplevel.scene_tree;

        xdg_surface.surface.events.commit.add(&toplevel.commit);
        xdg_surface.surface.events.map.add(&toplevel.map);
        xdg_surface.surface.events.unmap.add(&toplevel.unmap);
        xdg_toplevel.events.destroy.add(&toplevel.destroy);
        xdg_toplevel.events.set_title.add(&toplevel.set_title);
    }

    fn newXdgPopup(_: *wl.Listener(*wlr.XdgPopup), xdg_popup: *wlr.XdgPopup) void {
        const xdg_surface = xdg_popup.base;
        const parent = wlr.XdgSurface.tryFromWlrSurface(xdg_popup.parent orelse return) orelse return;
        const parent_tree = @as(?*wlr.SceneTree, @ptrCast(@alignCast(parent.data))) orelse return;
        const scene_tree = parent_tree.createSceneXdgSurface(xdg_surface) catch return;
        xdg_surface.data = scene_tree;

        const popup = gpa.create(Popup) catch return;
        popup.* = .{ .xdg_popup = xdg_popup };
        xdg_surface.surface.events.commit.add(&popup.commit);
        xdg_popup.events.destroy.add(&popup.destroy);
    }

    fn newDecoration(_: *wl.Listener(*wlr.XdgToplevelDecorationV1), deco: *wlr.XdgToplevelDecorationV1) void {
        const d = gpa.create(Decoration) catch return;
        d.* = .{ .deco = deco };
        deco.events.request_mode.add(&d.request_mode);
        deco.events.destroy.add(&d.destroy);
        if (deco.toplevel.base.initialized) _ = deco.setMode(.server_side);
    }

    /// The pane a new window belongs to: the one waiting for its app-id, or,
    /// for a window nobody asked for, a new split beside the focused pane.
    fn claimPane(server: *Server, toplevel: *Toplevel) ?*Pane {
        var panes: std.ArrayList(*Pane) = .empty;
        defer panes.deinit(gpa);
        server.allPanes(&panes);

        if (toplevel.xdg_toplevel.app_id) |id| {
            const app_id = std.mem.span(id);
            for (panes.items) |pane| {
                if (pane.toplevel == null and std.mem.eql(u8, pane.app_id, app_id)) return pane;
            }
        }
        return null;
    }

    // ------------------------------------------------------------ input

    fn newInput(listener: *wl.Listener(*wlr.InputDevice), device: *wlr.InputDevice) void {
        const server: *Server = @fieldParentPtr("new_input", listener);
        switch (device.type) {
            .keyboard => Keyboard.create(server, device, false) catch |err| {
                log.err("failed to create keyboard: {}", .{err});
                return;
            },
            .pointer => server.cursor.attachInputDevice(device),
            else => {},
        }
        server.seat.setCapabilities(.{
            .pointer = true,
            .keyboard = server.keyboards.length() > 0,
        });
    }

    fn newVirtualKeyboard(listener: *wl.Listener(*wlr.VirtualKeyboardV1), vkb: *wlr.VirtualKeyboardV1) void {
        const server: *Server = @fieldParentPtr("new_virtual_keyboard", listener);
        Keyboard.create(server, &vkb.keyboard.base, true) catch |err| {
            log.err("failed to create virtual keyboard: {}", .{err});
        };
    }

    fn requestSetCursor(
        listener: *wl.Listener(*wlr.Seat.event.RequestSetCursor),
        event: *wlr.Seat.event.RequestSetCursor,
    ) void {
        const server: *Server = @fieldParentPtr("request_set_cursor", listener);
        if (event.seat_client == server.seat.pointer_state.focused_client)
            server.cursor.setSurface(event.surface, event.hotspot_x, event.hotspot_y);
    }

    fn requestSetSelection(
        listener: *wl.Listener(*wlr.Seat.event.RequestSetSelection),
        event: *wlr.Seat.event.RequestSetSelection,
    ) void {
        const server: *Server = @fieldParentPtr("request_set_selection", listener);
        server.seat.setSelection(event.source, event.serial);
    }

    // Without this the seat never takes what a pane selects, and a middle
    // click has nothing to paste.
    fn requestSetPrimarySelection(
        listener: *wl.Listener(*wlr.Seat.event.RequestSetPrimarySelection),
        event: *wlr.Seat.event.RequestSetPrimarySelection,
    ) void {
        const server: *Server = @fieldParentPtr("request_set_primary_selection", listener);
        server.seat.setPrimarySelection(event.source, event.serial);
    }

    fn cursorMotion(listener: *wl.Listener(*wlr.Pointer.event.Motion), event: *wlr.Pointer.event.Motion) void {
        const server: *Server = @fieldParentPtr("cursor_motion", listener);
        server.cursor.move(event.device, event.delta_x, event.delta_y);
        server.processCursorMotion(event.time_msec);
    }

    fn cursorMotionAbsolute(
        listener: *wl.Listener(*wlr.Pointer.event.MotionAbsolute),
        event: *wlr.Pointer.event.MotionAbsolute,
    ) void {
        const server: *Server = @fieldParentPtr("cursor_motion_absolute", listener);
        var x = event.x;
        var y = event.y;
        // Each outer window has its own pointer; its positions are that window's.
        if (event.device.type == .pointer) {
            const name = std.mem.span(event.device.toPointer().output_name);
            for (server.windows.items) |w| {
                if (std.mem.eql(u8, std.mem.span(w.wlr_output.name), name)) {
                    server.cursor.mapInputToOutput(event.device, w.wlr_output);
                    // The backend divides the desktop's position by the
                    // buffer size, but the desktop counts in its own units,
                    // which the window is LOGICAL_W x LOGICAL_H of.
                    if (w.host != null and w.logical_w > 0 and w.logical_h > 0) {
                        x *= @as(f64, @floatFromInt(w.wlr_output.width)) / @as(f64, @floatFromInt(w.logical_w));
                        y *= @as(f64, @floatFromInt(w.wlr_output.height)) / @as(f64, @floatFromInt(w.logical_h));
                    }
                    break;
                }
            }
        }
        server.cursor.warpAbsolute(event.device, x, y);
        server.processCursorMotion(event.time_msec);
    }

    const Hit = struct { pane: *Pane, surface: *wlr.Surface, sx: f64, sy: f64 };

    fn surfaceAt(server: *Server, lx: f64, ly: f64) ?Hit {
        const pane = server.paneAt(lx, ly) orelse return null;
        const window = pane.tab.window;
        const t = pane.toplevel orelse return null;
        if (!t.mapped) return null;
        // (the terminal lies below the pane's line, when there is one)
        const px = lx - @as(f64, @floatFromInt(window.x + pane.box.x + t.scene_tree.node.x));
        const py = ly - @as(f64, @floatFromInt(window.y + pane.box.y + t.scene_tree.node.y));
        var sx: f64 = 0;
        var sy: f64 = 0;
        const surface = t.xdg_toplevel.base.surfaceAt(px, py, &sx, &sy) orelse return null;
        return .{ .pane = pane, .surface = surface, .sx = sx, .sy = sy };
    }

    fn processCursorMotion(server: *Server, time_msec: u32) void {
        if (server.drag) |d| return server.dragTo(d);
        if (server.palette) |p| {
            if (server.paletteAt(p)) |hit| {
                server.seat.pointerNotifyEnter(hit.surface, hit.sx, hit.sy);
                server.seat.pointerNotifyMotion(time_msec, hit.sx, hit.sy);
            } else {
                server.cursor.setXcursor(server.cursor_mgr, "default");
                server.seat.pointerClearFocus();
            }
            return;
        }
        server.buttonPointer();
        if (server.calloutPointer()) {
            server.cursor.setXcursor(server.cursor_mgr, "default");
            server.seat.pointerClearFocus();
            return;
        }
        if (server.dividerUnderCursor()) |d| {
            server.seat.pointerClearFocus();
            server.cursor.setXcursor(server.cursor_mgr, if (d.node.kind.split.dir == .right) "col-resize" else "row-resize");
            return;
        }
        if (server.surfaceAt(server.cursor.x, server.cursor.y)) |hit| {
            server.seat.pointerNotifyEnter(hit.surface, hit.sx, hit.sy);
            server.seat.pointerNotifyMotion(time_msec, hit.sx, hit.sy);
        } else {
            server.cursor.setXcursor(server.cursor_mgr, "default");
            server.seat.pointerClearFocus();
        }
    }

    fn cursorButton(listener: *wl.Listener(*wlr.Pointer.event.Button), event: *wlr.Pointer.event.Button) void {
        const server: *Server = @fieldParentPtr("cursor_button", listener);
        if (server.drag != null) {
            // The press that took the divider was ours; so is its release.
            if (event.state == .released and event.button == btn_left) {
                server.drag = null;
                server.processCursorMotion(event.time_msec);
            }
            return;
        }
        if (server.chooser != null) {
            if (event.state == .pressed) server.closeChooser();
            return;
        }
        if (server.palette) |p| {
            // A click beside it puts it away.
            if (server.paletteAt(p) != null) {
                _ = server.seat.pointerNotifyButton(event.time_msec, event.button, event.state);
            } else if (event.state == .pressed) server.closePalette();
            return;
        }
        if (server.calloutUnder()) |c| {
            // (neither the press nor its release is the terminal's)
            if (event.state == .pressed and event.button == btn_left) server.calloutClick(c);
            return;
        }
        if (event.state == .pressed and event.button == btn_left) {
            if (server.dividerUnderCursor()) |d| {
                server.drag = d;
                return;
            }
        }
        if (event.state == .pressed) {
            if (server.windowAt(server.cursor.x, server.cursor.y)) |window| {
                if (server.current != window) {
                    server.current = window;
                    server.syncFocus();
                }
                const x = server.cursor.x - @as(f64, @floatFromInt(window.x));
                const y = server.cursor.y - @as(f64, @floatFromInt(window.y));
                const n = window.tabs.items.len;
                if (y >= 0 and y < bar_height and x * server.scale >= @as(f64, @floatFromInt(window.button_x0))) {
                    server.run(.palette);
                    return;
                }
                if (y >= 0 and y < bar_height) {
                    const tw: i32 = if (n > 0) tabWidth(window.width, @intCast(n)) else 0;
                    const xi: i32 = @intFromFloat(@max(0, x));
                    const end = tw * @as(i32, @intCast(n));
                    if (xi >= end) {
                        const xp: i32 = @intFromFloat(x * server.scale);
                        if (xi < end + bar_plus and event.button == btn_left) {
                            server.run(.new_tab);
                        } else if (event.button == btn_left and xp >= window.note_x0 and xp < window.note_x1) {
                            server.noteClicked();
                        }
                        return;
                    }
                    const i: usize = @intCast(@divTrunc(xi, tw));
                    if (i >= n) return;
                    server.calloutQuiet();
                    // The "x", or the middle button anywhere on the tab: close it.
                    const on_x = tw >= tab_close_min and xi - tw * @as(i32, @intCast(i)) >= tw - tab_close;
                    if (event.button == btn_middle or (on_x and event.button == btn_left)) {
                        server.closeTab(window.tabs.items[i]);
                    } else if (event.button == btn_left) {
                        server.run(.{ .goto_tab = i });
                    }
                    return;
                }
                if (server.paneAt(server.cursor.x, server.cursor.y)) |pane| {
                    if (pane.tab.focus != pane) {
                        pane.tab.focus = pane;
                        server.arrange(window);
                    }
                }
            }
        }
        _ = server.seat.pointerNotifyButton(event.time_msec, event.button, event.state);
    }

    fn cursorAxis(listener: *wl.Listener(*wlr.Pointer.event.Axis), event: *wlr.Pointer.event.Axis) void {
        const server: *Server = @fieldParentPtr("cursor_axis", listener);
        server.seat.pointerNotifyAxis(
            event.time_msec,
            event.orientation,
            event.delta,
            event.delta_discrete,
            event.source,
            event.relative_direction,
        );
    }

    fn cursorFrame(listener: *wl.Listener(*wlr.Cursor), _: *wlr.Cursor) void {
        const server: *Server = @fieldParentPtr("cursor_frame", listener);
        server.seat.pointerNotifyFrame();
    }

    // ------------------------------------------------------------ ipc

    fn startIpc(server: *Server, display: []const u8) !void {
        const runtime = getenv("XDG_RUNTIME_DIR") orelse "/tmp";
        _ = runtime;
        _ = display;
        server.ipc_path = try gpa.dupeSentinel(u8, ipcPath(), 0);
        _ = std.c.unlink(server.ipc_path);

        const fd = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM | std.c.SOCK.CLOEXEC, 0);
        if (fd < 0) return error.SocketFailed;
        var addr: std.c.sockaddr.un = .{ .family = std.c.AF.UNIX, .path = undefined };
        if (server.ipc_path.len >= addr.path.len) return error.PathTooLong;
        @memset(&addr.path, 0);
        @memcpy(addr.path[0..server.ipc_path.len], server.ipc_path);
        if (std.c.bind(fd, @ptrCast(&addr), @sizeOf(std.c.sockaddr.un)) != 0) return error.BindFailed;
        if (std.c.listen(fd, 8) != 0) return error.ListenFailed;
        server.ipc_fd = fd;
        _ = setenv("TELEPORTTY_SOCK", server.ipc_path, 1);

        const loop = server.wl_server.getEventLoop();
        _ = try loop.addFd(*Server, fd, .{ .readable = true }, ipcReady, server);

        if (cfg.program_status and getenv("TELEPORTTY_RELAY") == null and tty.start()) {
            server.relay = true;
            _ = try loop.addFd(*Server, tty.notify_fd, .{ .readable = true }, ttyNews, server);
        }
    }

    fn ttyNews(_: c_int, _: wl.EventMask, server: *Server) c_int {
        const ev = gpa.create(tty.Event) catch return 0;
        defer gpa.destroy(ev);
        while (tty.next(ev)) server.paneNews(ev);
        return 0;
    }



    fn ipcReady(fd: c_int, _: wl.EventMask, server: *Server) c_int {
        const client = std.c.accept4(fd, null, null, std.c.SOCK.CLOEXEC);
        if (client < 0) return 0;
        defer _ = std.c.close(client);

        // A request is one short line; do not let a stuck client hold the loop.
        const tv: std.c.timeval = .{ .sec = 0, .usec = 200_000 };
        _ = std.c.setsockopt(client, std.c.SOL.SOCKET, std.c.SO.RCVTIMEO, &tv, @sizeOf(std.c.timeval));

        var buf: [1024]u8 = undefined;
        var len: usize = 0;
        // (a file descriptor may come beside the first piece: `pane-tty`)
        var came: c_int = -1;
        while (len < buf.len) {
            var beside: c_int = -1;
            const r = tty.recvWithFd(client, buf[len..], &beside);
            if (beside >= 0) {
                if (came >= 0) _ = std.c.close(came);
                came = beside;
            }
            if (r <= 0) break;
            len += @intCast(r);
            if (std.mem.indexOfScalar(u8, buf[0..len], '\n') != null) break;
        }
        const asked = std.mem.trim(u8, buf[0..len], " \t\r\n");
        if (std.mem.startsWith(u8, asked, "pane-tty ") and came >= 0) {
            // A pane's program, about to start: its terminal for ours.
            const key = std.fmt.parseInt(u32, asked[9..], 10) catch 0;
            const slave = (if (server.relay and key != 0) tty.add(key, came) else blk: {
                _ = std.c.close(came);
                break :blk null;
            }) orelse {
                _ = std.c.write(client, "no\n", 3);
                return 0;
            };
            _ = tty.sendWithFd(client, "ok\n", slave);
            _ = std.c.close(slave);
            return 0;
        }
        if (came >= 0) _ = std.c.close(came);
        var out: Out = .{};
        server.command(std.mem.trim(u8, buf[0..len], " \t\r\n"), &out);
        _ = std.c.write(client, &out.buf, out.len);
        return 0;
    }

    fn command(server: *Server, line: []const u8, out: *Out) void {
        if (std.mem.eql(u8, line, "dump")) return server.dump(out);
        if (std.mem.eql(u8, line, "palette-data")) return server.paletteData(out);
        if (std.mem.eql(u8, line, "delete-window")) {
            // Its sessions are ended; when the last one is gone, so is the
            // window, here and (shared) everywhere.
            const window = server.current orelse return;
            if (window.once) {
                window.wlr_output.destroy();
                return out.print("ok\n", .{});
            }
            for (window.tabs.items) |tab| server.closeTab(tab);
            return out.print("ok\n", .{});
        }
        if (std.mem.startsWith(u8, line, "move-tab ")) {
            const arg = std.mem.trim(u8, line[9..], " ");
            const window = server.current orelse return;
            const tab = window.currentTab() orelse return out.print("error: no tab\n", .{});
            if (window.once) return out.print("error: a one-time terminal stays in its window\n", .{});
            if (std.mem.eql(u8, arg, "new")) {
                if (window.tabs.items.len < 2) return out.print("error: it is the only tab of this window\n", .{});
                server.moving = tab;
                server.createOutput();
                return out.print("ok\n", .{});
            }
            const n = std.fmt.parseInt(usize, arg, 10) catch 0;
            if (n == 0 or n > server.windows.items.len) return out.print("error: move-tab new|N\n", .{});
            if (server.windows.items[n - 1].once) return out.print("error: a one-time window takes no sessions\n", .{});
            server.moveTab(tab, server.windows.items[n - 1]);
            return out.print("ok\n", .{});
        }
        if (std.mem.startsWith(u8, line, "goto ")) {
            var it = std.mem.tokenizeAny(u8, line[5..], " \t");
            const host = it.next() orelse return out.print("error: goto HOST SESSION\n", .{});
            const session = it.next() orelse return out.print("error: goto HOST SESSION\n", .{});
            if (!hostOk(host) or !(validName(session) or onceName(session))) return out.print("error: bad name\n", .{});
            return out.print("{s}\n", .{if (server.goTo(host, session)) "ok" else "error: failed"});
        }
        if (std.mem.startsWith(u8, line, "open ")) {
            // (without SESSION: a new session there)
            var it = std.mem.tokenizeAny(u8, line[5..], " \t");
            const host = it.next() orelse return out.print("error: open HOST [SESSION]\n", .{});
            const session = it.next();
            if (!hostOk(host) or (session != null and !validName(session.?))) return out.print("error: bad name\n", .{});
            const window = server.current orelse return;
            if (window.once and session != null) return out.print("error: a one-time window takes no sessions\n", .{});
            server.newTab(window, host, session) catch return out.print("error: failed\n", .{});
            server.arrange(window);
            return out.print("ok\n", .{});
        }
        if (std.mem.startsWith(u8, line, "connect ")) {
            // A new session on a machine named here, which joins the
            // workspace's machines.
            const host = std.mem.trim(u8, line[8..], " \t");
            if (!hostOk(host)) return out.print("error: a name ssh knows, or user@host\n", .{});
            const window = server.current orelse return;
            server.newTab(window, host, null) catch return out.print("error: failed\n", .{});
            server.arrange(window);
            if (!isLocalHost(host)) server.machineSet(host, true);
            return out.print("ok\n", .{});
        }
        if (std.mem.startsWith(u8, line, "forget-machine ")) {
            const host = std.mem.trim(u8, line[15..], " \t");
            if (!server.machineHas(host)) return out.print("error: not among the workspace's machines\n", .{});
            server.machineSet(host, false);
            return out.print("ok\n", .{});
        }
        if (std.mem.eql(u8, line, "machines")) {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            for (server.machines(arena.allocator())) |h| out.print("{s}\n", .{h});
            return;
        }
        if (std.mem.eql(u8, line, "share")) return out.print("{s}\n", .{server.shareOn()});
        if (std.mem.eql(u8, line, "unshare")) {
            server.ws.shared = false;
            server.shareStop();
            server.saveNow();
            return out.print("ok\n", .{});
        }
        if (std.mem.eql(u8, line, "sharing")) {
            const ws = &server.ws;
            if (!ws.has_uuid) return out.print("shared\tno\n", .{});
            out.print("shared\t{s}\nuuid\t{s}\n", .{ if (ws.shared) "yes" else "no", ws.uuid });
            out.print("helper\t{s}\n", .{if (server.sync == null) "not running" else if (server.sync_ready) "ready" else "connecting"});
            if (server.sync_of > 0) out.print("last publish\t{d}/{d} relays\n", .{ server.sync_ok, server.sync_of });
            out.print("relays\t{s}\n", .{relays_from});
            if (getenv("TELEPORTTY_RELAYS")) |r| if (!std.mem.eql(u8, relays_from, "built-in")) {
                var it = std.mem.tokenizeAny(u8, r, ", ");
                while (it.next()) |url| out.print("relay\t{s}\n", .{url});
            };
            return;
        }
        if (std.mem.eql(u8, line, "windows")) {
            server.orderFill();
            for (server.windows.items) |w| {
                if (w.listing) out.print("list\n", .{}) else if (w.once) out.print("once\t{s}\t{s}\n", .{ w.id(), w.name() }) else out.print("open\t{s}\t{s}\n", .{ w.id(), w.name() });
            }
            for (server.detached.items) |r| {
                const sm = summary(r);
                out.print("closed\t{s}\t{s}\t{s}\n", .{ sm.id(), sm.name(), sm.sessions() });
            }
            return;
        }
        if (std.mem.eql(u8, line, "update")) {
            out.print("version\t{s}\n", .{version});
            out.print("checks\t{s}\n", .{if (server.updatesOn()) "on" else "off"});
            out.print("update\t{s}\t{s}\n", .{ @tagName(server.update_state), server.update_version[0..server.update_version_len] });
            if (server.dev_found_len > 0) out.print("dev\t{s}\n", .{server.dev_found[0..server.dev_found_len]});
            if (server.updater != null) out.print("busy\n", .{});
            if (server.update_error_len > 0) out.print("error\t{s}\n", .{server.update_error[0..server.update_error_len]});
            return;
        }
        if (std.mem.eql(u8, line, "update check") or std.mem.eql(u8, line, "update apply")) {
            if (server.updater != null) return out.print("error: busy\n", .{});
            if (line[7] == 'a' and server.update_state != .available) return out.print("error: no newer release is known (update check)\n", .{});
            server.updateRun(if (line[7] == 'a') "apply" else "check");
            return out.print("ok\n", .{});
        }
        if (std.mem.eql(u8, line, "update check --dev") or std.mem.eql(u8, line, "update apply --dev")) {
            // The newest build of main, for who asks by this command: it
            // is looked for and offered nowhere else.
            if (server.updater != null) return out.print("error: busy\n", .{});
            server.updateRun(if (line[7] == 'a') "apply-dev" else "check-dev");
            return out.print("ok: `teleportty-wl msg update` says what came of it\n", .{});
        }
        if (std.mem.eql(u8, line, "restart") or std.mem.eql(u8, line, "restart --force")) {
            if (line.len == 7 and server.askFirst("restart --force")) return out.print("asked: {d} one-time terminal(s) would end (restart --force does not ask)\n", .{server.onceCount()});
            out.print("ok\n", .{});
            return server.restartNow();
        }
        if (std.mem.eql(u8, line, "quit --force")) {
            out.print("ok\n", .{});
            return server.leave();
        }
        if (std.mem.eql(u8, line, "quit") and server.onceCount() > 0) {
            if (server.askFirst("quit --force")) return out.print("asked: {d} one-time terminal(s) would end (quit --force does not ask)\n", .{server.onceCount()});
        }
        if (std.mem.eql(u8, line, "launch") or std.mem.eql(u8, line, "list-window")) {
            // Started again while it runs: as a start, in a window more.
            if (line[1] == 'a' and !cfg.start_list) {
                server.newWindow("");
                return out.print("ok\n", .{});
            }
            if (server.listingWindow()) |w| {
                server.raise(w);
                if (server.palette == null) server.showList(w);
                return out.print("ok\n", .{});
            }
            server.list_next = true;
            server.createOutput();
            const came = !server.list_next;
            server.list_next = false;
            return out.print("{s}\n", .{if (came) "ok" else "error: no window came"});
        }
        if (std.mem.eql(u8, line, "new-window") or std.mem.startsWith(u8, line, "new-window ")) {
            var name = std.mem.trim(u8, line[10..], " ");
            const once = std.mem.eql(u8, name, "--once") or std.mem.startsWith(u8, name, "--once ");
            if (once) name = std.mem.trim(u8, name[6..], " ");
            if (name.len > 0 and !nameOk(name)) return out.print("error: a name is 1 to 64 bytes, without control characters, \" or \\\n", .{});
            if (once) return out.print("{s}\n", .{if (server.newOnceWindow(name)) "ok" else "error: no window came"});
            server.newWindow(name);
            return out.print("ok\n", .{});
        }
        if (std.mem.startsWith(u8, line, "orphans ")) {
            // A window of these sessions of this machine, a tab each.
            var it = std.mem.tokenizeScalar(u8, line[8..], ' ');
            var n: usize = 0;
            while (it.next()) |name| : (n += 1) {
                if (!validName(name)) return out.print("error: bad name\n", .{});
            }
            if (n == 0) return out.print("error: orphans SESSION...\n", .{});
            server.openOrphans(line[8..]);
            return out.print("ok\n", .{});
        }
        if (std.mem.startsWith(u8, line, "show-window ")) {
            // The window of this name (or id): opened, or brought forward.
            const what = std.mem.trim(u8, line[12..], " ");
            for (server.windows.items) |w| {
                if (w.listing or !(std.mem.eql(u8, w.name(), what) or std.mem.eql(u8, w.id(), what))) continue;
                server.raise(w);
                return out.print("ok\n", .{});
            }
            const i = server.findClosed(what) orelse return out.print("error: no such window\n", .{});
            server.openClosed(i);
            return out.print("ok\n", .{});
        }
        if (std.mem.eql(u8, line, "order")) {
            // Every window, open or not, as the workspace lists them.
            server.orderFill();
            for (server.order.items) |id| {
                for (server.windows.items) |w| {
                    if (std.mem.eql(u8, w.id(), id)) out.print("open\t{s}\t{s}\n", .{ id, w.name() });
                }
                if (server.findClosed(id)) |i| out.print("closed\t{s}\t{s}\n", .{ id, summary(server.detached.items[i]).name() });
            }
            return;
        }
        if (std.mem.startsWith(u8, line, "open-window ")) {
            const i = server.findClosed(std.mem.trim(u8, line[12..], " ")) orelse return out.print("error: no such closed window\n", .{});
            server.openClosed(i);
            return out.print("ok\n", .{});
        }
        if (std.mem.startsWith(u8, line, "forget-window ")) {
            // The sessions are not touched; only the record of the window goes.
            const i = server.findClosed(std.mem.trim(u8, line[14..], " ")) orelse return out.print("error: no such closed window\n", .{});
            const record = server.detached.orderedRemove(i);
            server.noteDeleted(summary(record).id());
            gpa.free(record);
            server.saveNow();
            server.syncSoon();
            return out.print("ok\n", .{});
        }
        if (std.mem.startsWith(u8, line, "delete-closed ")) {
            // The closed window and its sessions.
            const i = server.findClosed(std.mem.trim(u8, line[14..], " ")) orelse return out.print("error: no such closed window\n", .{});
            const record = server.detached.orderedRemove(i);
            defer gpa.free(record);
            if (std.json.parseFromSlice(std.json.Value, gpa, record, .{ .allocate = .alloc_always })) |parsed| {
                defer parsed.deinit();
                if (parsed.value == .object) if (parsed.value.object.get("tabs")) |tabs| if (tabs == .array) {
                    for (tabs.array.items) |t| {
                        if (t == .object) if (t.object.get("layout")) |l| endSessionsOf(l);
                    }
                };
            } else |_| {}
            server.noteDeleted(summary(record).id());
            server.saveNow();
            server.syncSoon();
            if (server.chooser != null) server.remoteChanged();
            return out.print("ok\n", .{});
        }
        if (std.mem.startsWith(u8, line, "move-window ")) {
            // Where the window stands in the lists (shared, as the order is).
            const arg = std.mem.trim(u8, line[12..], " ");
            const up = std.mem.eql(u8, arg, "up");
            if (!up and !std.mem.eql(u8, arg, "down")) return out.print("error: move-window up|down\n", .{});
            const window = server.current orelse return;
            if (window.once) return out.print("error: a one-time window is not in the list\n", .{});
            server.orderFill();
            const i = server.orderOf(window.id());
            const n = server.order.items.len;
            if (i >= n or (up and i == 0) or (!up and i + 1 >= n)) return out.print("error: it is at the end\n", .{});
            std.mem.swap([]u8, &server.order.items[i], &server.order.items[if (up) i - 1 else i + 1]);
            server.orderFill();
            server.saveNow();
            server.syncSoon();
            return out.print("ok\n", .{});
        }
        if (std.mem.startsWith(u8, line, "rename-workspace ")) {
            var name_buf: [64]u8 = undefined;
            const new = cleanName(&name_buf, std.mem.trim(u8, line[17..], " "));
            if (new.len == 0) return out.print("error: 1 to 64 bytes, one line\n", .{});
            const copy = gpa.dupe(u8, new) catch return;
            if (server.ws.name.len > 0) gpa.free(server.ws.name);
            server.ws.name = copy;
            for (server.windows.items) |w| server.drawBar(w);
            server.saveNow();
            server.syncSoon();
            return out.print("ok\n", .{});
        }
        if (std.mem.startsWith(u8, line, "rename-window ")) {
            const new = std.mem.trim(u8, line[14..], " ");
            const window = server.current orelse return;
            if (!textOk(new)) return out.print("error: 1 to 64 bytes of UTF-8, without quotes, backslashes and control characters\n", .{});
            window.setName(new);
            server.drawBar(window);
            server.saveNow();
            server.syncSoon();
            return out.print("ok\n", .{});
        }
        if (std.mem.eql(u8, line, "rename-tab") or std.mem.startsWith(u8, line, "rename-tab ")) {
            // (no name: the tab is called after its terminal again)
            const new = std.mem.trim(u8, line[10..], " ");
            const window = server.current orelse return;
            const tab = window.currentTab() orelse return out.print("error: no tab\n", .{});
            if (new.len > 0 and !textOk(new)) return out.print("error: 1 to 64 bytes of UTF-8, without quotes, backslashes and control characters\n", .{});
            tab.setName(new);
            server.drawBar(window);
            server.saveNow();
            server.syncSoon();
            return out.print("ok\n", .{});
        }
        if (std.mem.startsWith(u8, line, "window ")) {
            const n = std.fmt.parseInt(usize, std.mem.trim(u8, line[7..], " "), 10) catch 0;
            if (n == 0 or n > server.windows.items.len) return out.print("error: no such window\n", .{});
            server.current = server.windows.items[n - 1];
            server.syncFocus();
            return out.print("ok\n", .{});
        }
        if (parseAction(line)) |action| {
            server.run(action);
            out.print("ok\n", .{});
        } else {
            out.print("error: unknown command\n", .{});
        }
    }

    fn dump(server: *Server, out: *Out) void {
        const cur = if (server.current) |c| std.mem.indexOfScalar(*Window, server.windows.items, c) orelse 0 else 0;
        out.print("{{\"current_window\":{d},\"detached\":{d},\"windows\":[", .{ cur + 1, server.detached.items.len });
        for (server.windows.items, 0..) |window, wi| {
            if (wi > 0) out.print(",", .{});
            out.print("{{\"width\":{d},\"height\":{d},\"current\":{d},\"once\":{},\"tabs\":[", .{ window.width, window.height, window.cur, window.once });
            for (window.tabs.items, 0..) |tab, i| {
                if (i > 0) out.print(",", .{});
                out.print("{{\"zoom\":{},\"name\":\"{s}\",\"layout\":", .{ tab.zoom, tab.name() });
                if (tab.root) |root| dumpNode(root, tab, out) else out.print("null", .{});
                out.print("}}", .{});
            }
            out.print("]}}", .{});
        }
        out.print("]}}\n", .{});
    }

    fn dumpNode(node: *Node, tab: *Tab, out: *Out) void {
        switch (node.kind) {
            .leaf => |p| out.print(
                "{{\"pane\":{{\"host\":\"{s}\",\"session\":\"{s}\",\"focused\":{},\"mapped\":{},\"box\":[{d},{d},{d},{d}],\"status\":\"{s}\",\"unseen\":{},\"away\":{}}}}}",
                .{ p.host, p.session, tab.focus == p, p.toplevel != null and p.toplevel.?.mapped, p.box.x, p.box.y, p.box.width, p.box.height, @tagName(p.status.state), p.status.unseen, p.status.away },
            ),
            .split => |s| {
                out.print("{{\"split\":\"{s}\",\"ratio\":{d:.3},\"children\":[", .{ @tagName(s.dir), s.ratio });
                dumpNode(s.a, tab, out);
                out.print(",", .{});
                dumpNode(s.b, tab, out);
                out.print("]}}", .{});
            },
        }
    }
};

/// A reply being built; what does not fit is cut off.
const Out = struct {
    buf: [64 * 1024]u8 = undefined,
    len: usize = 0,
    overflow: bool = false,

    fn print(out: *Out, comptime fmt: []const u8, args: anytype) void {
        const s = std.fmt.bufPrint(out.buf[out.len..], fmt, args) catch {
            out.overflow = true;
            return;
        };
        out.len += s.len;
    }
};

// ---------------------------------------------------------------- surfaces

const Toplevel = struct {
    server: *Server,
    xdg_toplevel: *wlr.XdgToplevel,
    scene_tree: *wlr.SceneTree,
    pane: ?*Pane = null,
    /// It is the palette, not the terminal of a pane.
    overlay: bool = false,
    mapped: bool = false,

    commit: wl.Listener(*wlr.Surface) = .init(handleCommit),
    map: wl.Listener(void) = .init(handleMap),
    unmap: wl.Listener(void) = .init(handleUnmap),
    destroy: wl.Listener(void) = .init(handleDestroy),
    set_title: wl.Listener(void) = .init(handleSetTitle),

    fn resize(toplevel: *Toplevel, w: i32, h: i32) void {
        const pane = toplevel.pane orelse return;
        if (!toplevel.xdg_toplevel.base.initialized) return;
        if (pane.sent_w == w and pane.sent_h == h) return;
        pane.sent_w = w;
        pane.sent_h = h;
        _ = toplevel.xdg_toplevel.setSize(w, h);
    }

    fn handleCommit(listener: *wl.Listener(*wlr.Surface), _: *wlr.Surface) void {
        const toplevel: *Toplevel = @fieldParentPtr("commit", listener);
        // (a terminal that drew may have another size in cells now)
        tty.sizesMayChange();
        if (!toplevel.xdg_toplevel.base.initial_commit) return;
        const server = toplevel.server;

        var it = server.decoration_mgr.decorations.iterator(.forward);
        while (it.next()) |deco| {
            if (deco.toplevel == toplevel.xdg_toplevel) _ = deco.setMode(.server_side);
        }

        if (server.palette) |*p| if (p.toplevel == null) if (toplevel.xdg_toplevel.app_id) |id| {
            if (std.mem.eql(u8, std.mem.span(id), palette_app_id)) {
                toplevel.overlay = true;
                p.toplevel = toplevel;
                toplevel.scene_tree.node.reparent(p.tree);
                toplevel.scene_tree.node.setEnabled(true);
                _ = toplevel.xdg_toplevel.setSize(p.box.width, p.box.height);
                server.placePalette();
                return;
            }
        };
        const pane = server.claimPane(toplevel) orelse {
            log.info("refusing window with app-id {?s}", .{toplevel.xdg_toplevel.app_id});
            // Not one of ours (something started by hand inside): refuse it,
            // the layout has no place for windows without a session.
            toplevel.xdg_toplevel.sendClose();
            _ = toplevel.xdg_toplevel.setSize(0, 0);
            return;
        };
        toplevel.pane = pane;
        pane.toplevel = toplevel;
        toplevel.scene_tree.node.reparent(pane.tree);
        toplevel.scene_tree.node.setPosition(0, 0);
        toplevel.scene_tree.node.setEnabled(true);
        pane.dim.node.raiseToTop();

        _ = toplevel.xdg_toplevel.setTiled(.{ .top = true, .bottom = true, .left = true, .right = true });
        toplevel.resize(pane.box.width, pane.box.height);
    }

    fn handleMap(listener: *wl.Listener(void)) void {
        const toplevel: *Toplevel = @fieldParentPtr("map", listener);
        toplevel.mapped = true;
        const server = toplevel.server;
        if (toplevel.pane) |pane| server.arrange(pane.tab.window);
        if (toplevel.overlay) {
            if (server.palette) |p| log.debug("palette on screen after {d} ms", .{nowMs() - p.asked_at});
            server.syncFocus();
        }
    }

    fn handleUnmap(listener: *wl.Listener(void)) void {
        const toplevel: *Toplevel = @fieldParentPtr("unmap", listener);
        toplevel.mapped = false;
        const server = toplevel.server;
        if (server.active == toplevel) server.active = null;
    }

    fn handleDestroy(listener: *wl.Listener(void)) void {
        const toplevel: *Toplevel = @fieldParentPtr("destroy", listener);
        const server = toplevel.server;

        toplevel.commit.link.remove();
        toplevel.map.link.remove();
        toplevel.unmap.link.remove();
        toplevel.destroy.link.remove();
        toplevel.set_title.link.remove();

        if (server.active == toplevel) server.active = null;
        if (server.palette) |*p| if (p.toplevel == toplevel) {
            // The palette is done (it ends when something is chosen).
            p.toplevel = null;
            if (!server.leaving) server.closePalette();
        };
        const pane = toplevel.pane;
        if (pane) |p| {
            p.toplevel = null;
        }
        gpa.destroy(toplevel);
        if (pane) |p| {
            if (!server.leaving) server.removePane(p);
        }
    }

    fn handleSetTitle(listener: *wl.Listener(void)) void {
        const toplevel: *Toplevel = @fieldParentPtr("set_title", listener);
        const server = toplevel.server;
        const pane = toplevel.pane orelse return;
        server.drawBar(pane.tab.window);
    }
};

const Popup = struct {
    xdg_popup: *wlr.XdgPopup,

    commit: wl.Listener(*wlr.Surface) = .init(handleCommit),
    destroy: wl.Listener(void) = .init(handleDestroy),

    fn handleCommit(listener: *wl.Listener(*wlr.Surface), _: *wlr.Surface) void {
        const popup: *Popup = @fieldParentPtr("commit", listener);
        if (popup.xdg_popup.base.initial_commit) {
            _ = popup.xdg_popup.base.scheduleConfigure();
        }
    }

    fn handleDestroy(listener: *wl.Listener(void)) void {
        const popup: *Popup = @fieldParentPtr("destroy", listener);
        popup.commit.link.remove();
        popup.destroy.link.remove();
        gpa.destroy(popup);
    }
};

/// Panes are tiled and never draw a title bar of their own.
const Decoration = struct {
    deco: *wlr.XdgToplevelDecorationV1,

    request_mode: wl.Listener(*wlr.XdgToplevelDecorationV1) = .init(handleRequestMode),
    destroy: wl.Listener(*wlr.XdgToplevelDecorationV1) = .init(handleDestroy),

    fn handleRequestMode(listener: *wl.Listener(*wlr.XdgToplevelDecorationV1), deco: *wlr.XdgToplevelDecorationV1) void {
        _ = listener;
        if (deco.toplevel.base.initialized) _ = deco.setMode(.server_side);
    }

    fn handleDestroy(listener: *wl.Listener(*wlr.XdgToplevelDecorationV1), _: *wlr.XdgToplevelDecorationV1) void {
        const d: *Decoration = @fieldParentPtr("destroy", listener);
        d.request_mode.link.remove();
        d.destroy.link.remove();
        gpa.destroy(d);
    }
};

// ---------------------------------------------------------------- keyboard

const Keyboard = struct {
    server: *Server,
    link: wl.list.Link = undefined,
    device: *wlr.InputDevice,
    virtual: bool = false,

    modifiers: wl.Listener(*wlr.Keyboard) = .init(handleModifiers),
    key: wl.Listener(*wlr.Keyboard.event.Key) = .init(handleKey),
    destroy: wl.Listener(*wlr.InputDevice) = .init(handleDestroy),

    /// A virtual keyboard (an input method, wtype) brings its own keymap.
    fn create(server: *Server, device: *wlr.InputDevice, virtual: bool) !void {
        const keyboard = try gpa.create(Keyboard);
        errdefer gpa.destroy(keyboard);
        keyboard.* = .{ .server = server, .device = device, .virtual = virtual };

        const wlr_keyboard = device.toKeyboard();
        if (!virtual) {
            // Layout from XKB_DEFAULT_LAYOUT and friends, else the system default.
            const context = xkb.Context.new(.no_flags) orelse return error.ContextFailed;
            defer context.unref();
            const names: xkb.RuleNames = .{
                .rules = null,
                .model = if (cfg.xkb_model) |v| v.ptr else null,
                .layout = if (cfg.xkb_layout) |v| v.ptr else null,
                .variant = if (cfg.xkb_variant) |v| v.ptr else null,
                .options = if (cfg.xkb_options) |v| v.ptr else null,
            };
            const keymap = xkb.Keymap.newFromNames(context, &names, .no_flags) orelse return error.KeymapFailed;
            defer keymap.unref();
            const use = if (cfg.xkb_layout == null and device.isWl()) server.host_keymap orelse keymap else keymap;
            if (!wlr_keyboard.setKeymap(use)) return error.SetKeymapFailed;
        }
        wlr_keyboard.setRepeatInfo(server.repeat_rate, server.repeat_delay);

        wlr_keyboard.events.modifiers.add(&keyboard.modifiers);
        wlr_keyboard.events.key.add(&keyboard.key);
        device.events.destroy.add(&keyboard.destroy);

        if (!virtual) server.seat.setKeyboard(wlr_keyboard);
        server.keyboards.append(keyboard);
        server.seat.setCapabilities(.{ .pointer = true, .keyboard = true });
    }

    fn handleModifiers(listener: *wl.Listener(*wlr.Keyboard), wlr_keyboard: *wlr.Keyboard) void {
        const keyboard: *Keyboard = @fieldParentPtr("modifiers", listener);
        // A virtual keyboard that has not sent its keymap yet has nothing to say.
        if (wlr_keyboard.keymap == null) return;
        if (keyboard.server.ime.grabFor(keyboard.device)) |grab| {
            grab.setKeyboard(wlr_keyboard);
            grab.sendModifiers(&wlr_keyboard.modifiers);
            return;
        }
        keyboard.server.seat.setKeyboard(wlr_keyboard);
        keyboard.server.ensureEntered();
        keyboard.server.seat.keyboardNotifyModifiers(&wlr_keyboard.modifiers);
    }

    fn handleKey(listener: *wl.Listener(*wlr.Keyboard.event.Key), event: *wlr.Keyboard.event.Key) void {
        const keyboard: *Keyboard = @fieldParentPtr("key", listener);
        const server = keyboard.server;
        const wlr_keyboard = keyboard.device.toKeyboard();

        if (wlr_keyboard.keymap == null) return;
        // (a callout the pointer brought goes; the key is not its own)
        if (event.state == .pressed) server.calloutQuiet();
        const grab = server.ime.grabFor(keyboard.device);
        // Keys an input method passes on were already looked at on the way in.
        const from_ime = keyboard.device.getVirtualKeyboard() != null and server.ime.input_method != null and grab == null and
            server.ime.input_method.?.keyboard_grab != null;
        if (server.chooser != null and !from_ime) {
            if (event.state == .pressed) {
                if (keyboard.binding(event.keycode + 8)) |action| {
                    if (action == .window_list) return server.closeChooser();
                }
                if (wlr_keyboard.xkb_state) |state| server.chooserKey(state.keyGetOneSym(event.keycode + 8));
            }
            return;
        }
        if (event.state == .pressed and !from_ime) {
            if (keyboard.binding(event.keycode + 8)) |action| {
                // While the palette is there, only its own key is ours.
                if (action == .close_window) {
                    // The key is still down when the desktop hands the keyboard
                    // to the next window, which is told so as a key pressed
                    // there: it must not close that one too.
                    const now = nowMs();
                    if (now - server.closed_by_key_at < 600) return;
                    server.closed_by_key_at = now;
                }
                if (server.palette == null or action == .palette) server.run(action);
                return;
            }
        }
        if (grab) |g| {
            g.setKeyboard(wlr_keyboard);
            g.sendKey(event.time_msec, event.keycode, event.state);
            return;
        }
        server.seat.setKeyboard(wlr_keyboard);
        server.ensureEntered();
        server.seat.keyboardNotifyKey(event.time_msec, event.keycode, event.state);
    }

    /// The application's own keys are taken here, whatever the pane runs.
    fn binding(keyboard: *Keyboard, keycode: xkb.Keycode) ?Action {
        const wlr_keyboard = keyboard.device.toKeyboard();
        const m = wlr_keyboard.getModifiers();
        const mods: Mods = .{ .ctrl = m.ctrl, .shift = m.shift, .alt = m.alt, .logo = m.logo };
        if (@as(u4, @bitCast(mods)) == 0) return null;

        const keymap = wlr_keyboard.keymap orelse return null;
        const state = wlr_keyboard.xkb_state orelse return null;
        // Level 0 of the key: Ctrl+Shift+T is looked up as "t".
        const layout_idx = state.keyGetLayout(keycode);
        for (keymap.keyGetSymsByLevel(keycode, layout_idx, 0)) |s| {
            for (bindings.items) |b| {
                if (b.sym == s and @as(u4, @bitCast(b.mods)) == @as(u4, @bitCast(mods))) return b.action;
            }
        }
        return null;
    }

    fn handleDestroy(listener: *wl.Listener(*wlr.InputDevice), _: *wlr.InputDevice) void {
        const keyboard: *Keyboard = @fieldParentPtr("destroy", listener);
        keyboard.link.remove();
        keyboard.modifiers.link.remove();
        keyboard.key.link.remove();
        keyboard.destroy.link.remove();
        gpa.destroy(keyboard);
    }
};

fn timestamp() posix.timespec {
    var timespec: posix.timespec = undefined;
    switch (posix.errno(posix.system.clock_gettime(posix.CLOCK.MONOTONIC, &timespec))) {
        .SUCCESS => return timespec,
        else => @panic("CLOCK_MONOTONIC not supported"),
    }
}

// ---------------------------------------------------------------- msg client

/// `teleportty-wl msg COMMAND...`: send one command to the running window
/// ($TELEPORTTY_SOCK, set for everything running inside it) and print the reply.
fn msgClient(args: []const [*:0]const u8) !void {
    const path = getenv("TELEPORTTY_SOCK") orelse blk: {
        // (one started under the project's earlier name still listens there)
        if (!displayExists(ipcPath()) and displayExists(oldIpcPath())) break :blk oldIpcPath();
        break :blk ipcPath();
    };
    const fd = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM, 0);
    if (fd < 0) return error.SocketFailed;
    var addr: std.c.sockaddr.un = .{ .family = std.c.AF.UNIX, .path = undefined };
    if (path.len >= addr.path.len) return error.PathTooLong;
    @memset(&addr.path, 0);
    @memcpy(addr.path[0..path.len], path);
    if (std.c.connect(fd, @ptrCast(&addr), @sizeOf(std.c.sockaddr.un)) != 0) {
        std.debug.print("teleportty-wl msg: cannot connect to {s}\n", .{path});
        std.process.exit(1);
    }
    for (args, 0..) |a, i| {
        if (i > 0) _ = std.c.write(fd, " ", 1);
        const s = std.mem.span(a);
        _ = std.c.write(fd, s.ptr, s.len);
    }
    _ = std.c.write(fd, "\n", 1);
    var buf: [4096]u8 = undefined;
    while (true) {
        const r = std.c.read(fd, &buf, buf.len);
        if (r <= 0) break;
        _ = std.c.write(1, &buf, @intCast(r));
    }
}
