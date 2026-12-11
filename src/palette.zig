//! `teleportty-wl palette`: the command palette, as a program in a terminal the
//! running teleportty lays over its window (see "palette" in main.zig).
//!
//! One field to type in and one list: the things that can be done, the
//! sessions and the windows, narrowed by what is typed. What there is comes
//! from teleportty (`palette-data`); what is chosen goes back as a command,
//! as `teleportty-wl msg` would send it. Then the program ends, and with it the
//! terminal and the palette.
//!
//! The terminal does the hard parts: fonts, wide characters, the input
//! method. Here are plain escape sequences, no library.

const std = @import("std");

const gpa = std.heap.c_allocator;

/// The C library's `struct termios`, as a block of bytes: it is only
/// handed back and forth, and it is larger than the kernel's (which is what
/// Zig's std describes), so room for the larger one.
const Termios = extern struct { bytes: [256]u8 align(16) = @splat(0) };
extern "c" fn tcgetattr(fd: c_int, t: *Termios) c_int;
extern "c" fn tcsetattr(fd: c_int, how: c_int, t: *const Termios) c_int;
extern "c" fn cfmakeraw(t: *Termios) void;
extern "c" fn popen(command: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
extern "c" fn pclose(f: *anyopaque) c_int;
extern "c" fn fgets(buf: [*]u8, n: c_int, f: *anyopaque) ?[*]u8;
/// (the buffer is libc's `struct tm`, which is smaller)
extern "c" fn localtime_r(t: *const i64, tm: *align(8) [128]u8) ?*anyopaque;
extern "c" fn strftime(s: [*]u8, max: usize, format: [*:0]const u8, tm: *align(8) const [128]u8) usize;

// ---------------------------------------------------------------- what there is

const Kind = enum { action, pane, window, host, new };

const Item = struct {
    kind: Kind,
    title: []const u8,
    /// shown dimmed after the title
    detail: []const u8 = "",
    /// more words to find it by, not shown
    alias: []const u8 = "",
    /// its key, shown at the right
    hint: []const u8 = "",
    /// the command that does it
    cmd: []const u8 = "",
    /// It needs a text first (this is what to ask); the text is added to CMD.
    ask: ?[]const u8 = null,
    /// ... and no text will do too.
    ask_empty: bool = false,
    /// It is asked again before it is done (this is the question).
    confirm: ?[]const u8 = null,
    /// Its answer is worth having: it is shown and put on the clipboard.
    show: bool = false,
    /// It waits for the user (its bell rang).
    waiting: bool = false,

    score: i32 = 0,
    /// which characters of the title were typed
    hits: [24]u16 = undefined,
    nhits: usize = 0,
};

const Row = union(enum) { gap, heading: []const u8, item: usize };

const Rgb = struct { r: u8 = 0, g: u8 = 0, b: u8 = 0 };

var arena_state = std.heap.ArenaAllocator.init(gpa);
const arena = arena_state.allocator();

var socket_path: []const u8 = "";
var hostname: []const u8 = "local";
/// The workspace's name, and whether it is shared: shown at the foot.
var workspace: []const u8 = "";
var is_shared = false;
var items: std.ArrayList(Item) = .empty;
var rows: std.ArrayList(Row) = .empty;
/// The key of each command, as teleportty has it bound.
var keys: std.StringHashMapUnmanaged([]const u8) = .empty;
/// The machines a new session can be asked for on: this one, those that
/// have a pane, those ssh has a name for.
var hosts: std.ArrayList([]const u8) = .empty;
/// The workspace's own list of machines (shared with it).
var machines: std.ArrayList([]const u8) = .empty;

var c_fg: Rgb = .{ .r = 0xe4, .g = 0xe5, .b = 0xe7 };
var c_dim: Rgb = .{ .r = 0x8b, .g = 0x8d, .b = 0x93 };
var c_accent: Rgb = .{ .r = 0x6e, .g = 0xa8, .b = 0xfe };
var c_sel: Rgb = .{ .r = 0x2c, .g = 0x2e, .b = 0x33 };
var c_bell: Rgb = .{ .r = 0xe5, .g = 0xc0, .b = 0x7b };
var c_line: Rgb = .{ .r = 0x3a, .g = 0x3c, .b = 0x42 };

var query: std.ArrayList(u8) = .empty;
/// where in QUERY the next character goes
var cursor: usize = 0;
/// the selected row
var sel: usize = 0;
var top: usize = 0;
/// Asking for a text for this item.
var asking: ?Item = null;
var message: []const u8 = "";
var cols: usize = 80;
var lines: usize = 24;

/// Send LINE to teleportty; its answer.
fn ask(line: []const u8) ?[]u8 {
    const fd = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM, 0);
    if (fd < 0) return null;
    defer _ = std.c.close(fd);
    var addr: std.c.sockaddr.un = .{ .family = std.c.AF.UNIX, .path = undefined };
    if (socket_path.len >= addr.path.len) return null;
    @memset(&addr.path, 0);
    @memcpy(addr.path[0..socket_path.len], socket_path);
    if (std.c.connect(fd, @ptrCast(&addr), @sizeOf(std.c.sockaddr.un)) != 0) return null;
    const tv: std.c.timeval = .{ .sec = 3, .usec = 0 };
    _ = std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.RCVTIMEO, &tv, @sizeOf(std.c.timeval));
    _ = std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.SNDTIMEO, &tv, @sizeOf(std.c.timeval));
    _ = std.c.write(fd, line.ptr, line.len);
    _ = std.c.write(fd, "\n", 1);
    var reply: std.ArrayList(u8) = .empty;
    var buf: [8192]u8 = undefined;
    while (true) {
        const r = std.c.read(fd, &buf, buf.len);
        if (r <= 0) break;
        reply.appendSlice(arena, buf[0..@intCast(r)]) catch return null;
    }
    return reply.items;
}

fn hexColor(text: []const u8) ?Rgb {
    if (text.len != 6) return null;
    const v = std.fmt.parseInt(u24, text, 16) catch return null;
    return .{ .r = @truncate(v >> 16), .g = @truncate(v >> 8), .b = @truncate(v) };
}

fn add(item: Item) void {
    var it = item;
    if (it.hint.len == 0) it.hint = keys.get(it.cmd) orelse "";
    items.append(arena, it) catch {};
}

fn fmt(comptime f: []const u8, args: anytype) []const u8 {
    return std.fmt.allocPrint(arena, f, args) catch "";
}

fn addHost(name: []const u8) void {
    if (!validName(name)) return;
    for (hosts.items) |h| if (std.mem.eql(u8, h, name)) return;
    hosts.append(arena, arena.dupe(u8, name) catch return) catch {};
}

/// The `Host` names of ~/.ssh/config (not the patterns).
fn sshHosts() void {
    const home = std.c.getenv("HOME") orelse return;
    var path_buf: [512]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/.ssh/config", .{std.mem.span(home)}, 0) catch return;
    const fd = std.c.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return;
    defer _ = std.c.close(fd);
    var text: std.ArrayList(u8) = .empty;
    var buf: [8192]u8 = undefined;
    while (text.items.len < 1024 * 1024) {
        const r = std.c.read(fd, &buf, buf.len);
        if (r <= 0) break;
        text.appendSlice(arena, buf[0..@intCast(r)]) catch return;
    }
    var it = std.mem.tokenizeAny(u8, text.items, "\r\n");
    while (it.next()) |line| {
        var words = std.mem.tokenizeAny(u8, line, " \t=");
        if (!std.ascii.eqlIgnoreCase(words.next() orelse continue, "host")) continue;
        while (words.next()) |name| {
            if (std.mem.indexOfAny(u8, name, "*?!") == null) addHost(name);
        }
    }
}

/// Opened as the list of the workspace's windows (at a start): those, and
/// a new one, and nothing else.
var list_mode = false;
var update_item: ?Item = null;
/// How many one-time terminals there are: a quit or a restart ends them,
/// so both are asked about first.
var n_once: usize = 0;

fn onceQuestion(what: []const u8) []const u8 {
    return fmt("{s} and end {d} one-time terminal{s}? (sessions keep running)", .{ what, n_once, if (n_once == 1) "" else "s" });
}

/// What a one-time window is called in a list: its name, if it has one.
fn onceTitle(name: []const u8) []const u8 {
    return if (name.len > 0) name else "one-time window";
}

/// What a pane is called: its session, or for a one-time terminal (`~N`)
/// what its terminal shows.
fn paneName(session: []const u8, title: []const u8) []const u8 {
    if (session.len == 0 or session[0] != '~') return session;
    return if (title.len > 0) title else "one-time terminal";
}
/// What lists the sessions of this machine ([session] list).
var list_cmd: []const u8 = "";

/// The time teleportty-wl gave its answer at.
var now_unix: u64 = 0;

fn number(text: []const u8) u64 {
    return std.fmt.parseInt(u64, text, 10) catch 0;
}

/// When something was last looked at, as shown at the right of its line
/// ("" if it is not known).
fn ago(at: u64) []const u8 {
    if (at == 0 or now_unix == 0) return "";
    const d = now_unix -| at;
    if (d < 60) return "viewed now";
    if (d < 60 * 60) return fmt("viewed {d} min ago", .{d / 60});
    if (d < 24 * 60 * 60) return fmt("viewed {d} h ago", .{d / (60 * 60)});
    if (d < 30 * 24 * 60 * 60) return fmt("viewed {d} d ago", .{d / (24 * 60 * 60)});
    var tm: [128]u8 align(8) = undefined;
    const t: i64 = @intCast(at);
    if (localtime_r(&t, &tm) == null) return "";
    var buf: [32]u8 = undefined;
    const n = strftime(&buf, buf.len, "%Y-%m-%d", &tm);
    return fmt("viewed {s}", .{buf[0..n]});
}

fn fmtZ(comptime f: []const u8, args: anytype) [*:0]const u8 {
    return (std.fmt.allocPrintSentinel(arena, f, args, 0) catch return "true").ptr;
}

fn load() bool {
    const data = ask("palette-data") orelse return false;

    const Pane = struct { host: []const u8, session: []const u8, title: []const u8, window: []const u8, tab: []const u8, waiting: bool, here: bool, window_id: []const u8, at: u64, msg: []const u8 };
    const Window = struct { open: bool, id: []const u8, name: []const u8, rest: []const u8, n: usize, at: u64, once: bool };
    var panes: std.ArrayList(Pane) = .empty;
    var windows: std.ArrayList(Window) = .empty;
    var n_open: usize = 0;
    var shared = false;

    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |line| {
        var f: [11][]const u8 = @splat("");
        var fi = std.mem.splitScalar(u8, line, '\t');
        var n: usize = 0;
        while (fi.next()) |x| : (n += 1) {
            if (n < f.len) f[n] = x;
        }
        const eq = std.mem.eql;
        if (eq(u8, f[0], "host")) {
            hostname = f[1];
        } else if (eq(u8, f[0], "colors")) {
            c_fg = hexColor(f[1]) orelse c_fg;
            c_dim = hexColor(f[2]) orelse c_dim;
            c_accent = hexColor(f[3]) orelse c_accent;
            c_sel = hexColor(f[4]) orelse c_sel;
            c_bell = hexColor(f[5]) orelse c_bell;
            c_line = hexColor(f[6]) orelse c_line;
        } else if (eq(u8, f[0], "shared")) {
            shared = eq(u8, f[1], "yes");
            is_shared = shared;
        } else if (eq(u8, f[0], "update")) {
            if (eq(u8, f[1], "available")) update_item = .{ .kind = .action, .title = fmt("Update to v{s}", .{f[2]}), .detail = "downloads it; applied at the next start", .cmd = "update apply" };
            if (eq(u8, f[1], "installed")) update_item = .{ .kind = .action, .title = fmt("Restart to apply v{s}", .{f[2]}), .detail = "sessions keep running", .alias = "update", .cmd = "restart" };
        } else if (eq(u8, f[0], "machine")) {
            if (f[1].len > 0) machines.append(arena, f[1]) catch {};
        } else if (eq(u8, f[0], "sessions")) {
            list_cmd = f[1];
        } else if (eq(u8, f[0], "now")) {
            now_unix = number(f[1]);
        } else if (eq(u8, f[0], "once")) {
            n_once = @intCast(number(f[1]));
        } else if (eq(u8, f[0], "workspace")) {
            workspace = f[1];
        } else if (eq(u8, f[0], "key")) {
            if (f[1].len > 0 and f[2].len > 0 and !keys.contains(f[1])) keys.put(arena, f[1], f[2]) catch {};
        } else if (eq(u8, f[0], "pane")) {
            panes.append(arena, .{ .host = f[1], .session = f[2], .title = f[3], .window = f[4], .tab = f[5], .waiting = f[6].len > 0, .here = f[7].len > 0, .window_id = f[8], .at = number(f[9]), .msg = f[10] }) catch {};
        } else if (eq(u8, f[0], "window")) {
            const open = eq(u8, f[1], "open");
            if (open) n_open += 1;
            windows.append(arena, .{ .open = open, .id = f[2], .name = f[3], .rest = f[4], .n = n_open, .at = number(f[5]), .once = eq(u8, f[6], "once") }) catch {};
        }
    }

    // (asked first where one-time terminals would end; `--force` is the
    // command that does not ask)
    if (n_once > 0) if (update_item) |*u| if (std.mem.eql(u8, u.cmd, "restart")) {
        u.detail = "sessions keep running; one-time terminals end";
        u.hint = keys.get("restart") orelse "";
        u.cmd = "restart --force";
        u.confirm = onceQuestion("Restart");
    };

    var here_name: []const u8 = "";
    var here_sessions: usize = 0;
    var here_once = false;
    for (windows.items) |w| {
        if (!w.open or w.rest.len == 0) continue;
        here_name = w.name;
        here_once = w.once;
        for (panes.items) |p| {
            if (std.mem.eql(u8, p.window_id, w.id)) here_sessions += 1;
        }
    }

    // The sessions of this machine that no window has, open or closed: they
    // are offered as one window more, "orphans" (as many as one line to
    // teleportty-wl takes).
    var orphans: std.ArrayList(u8) = .empty;
    var n_orphans: usize = 0;
    var more_orphans: usize = 0;
    if (popen(fmtZ("{s} 2>/dev/null", .{if (list_cmd.len > 0) list_cmd else "true"}), "r")) |f| {
        defer _ = pclose(f);
        var buf: [256]u8 = undefined;
        next: while (fgets(&buf, buf.len, f)) |_| {
            const name = std.mem.trim(u8, std.mem.sliceTo(&buf, 0), " \r\n");
            if (!validName(name)) continue;
            for (panes.items) |p| {
                if (std.mem.eql(u8, p.host, hostname) and std.mem.eql(u8, p.session, name)) continue :next;
            }
            for (windows.items) |w| {
                if (w.open) continue;
                var names = std.mem.tokenizeAny(u8, w.rest, ", ");
                while (names.next()) |s| {
                    if (std.mem.eql(u8, s, name)) continue :next;
                }
            }
            if (n_orphans >= 24 or orphans.items.len + name.len > 800) {
                more_orphans += 1;
                continue;
            }
            if (n_orphans > 0) orphans.append(arena, ' ') catch continue;
            orphans.appendSlice(arena, name) catch continue;
            n_orphans += 1;
        }
    }
    const orphans_text = fmt("{d} session{s} no window has{s} · {s}", .{
        n_orphans + more_orphans,
        if (n_orphans + more_orphans == 1) "" else "s",
        if (more_orphans > 0) fmt(" (takes {d})", .{n_orphans}) else "",
        orphans.items,
    });
    const orphans_cmd = fmt("orphans {s}", .{orphans.items});
    // (a window of that name there is already takes them: one line, not two)
    var orphans_own = n_orphans > 0;
    const takes = struct {
        fn f(w: Window, some: bool) bool {
            return some and !w.once and std.mem.eql(u8, w.name, "orphans");
        }
    }.f;

    if (list_mode) {
        add(.{ .kind = .action, .title = "New window...", .detail = "one terminal on this machine", .cmd = "new-window", .ask = "Name of the new window (empty: window N)", .ask_empty = true });
        // (no name is asked: it is not kept, and can be named later)
        add(.{ .kind = .action, .title = "New one-time window", .detail = "no session: what runs in it ends when it closes", .alias = "once temporary", .cmd = "new-window --once" });
        for (windows.items) |w| {
            if (w.open) {
                if (w.rest.len > 0) continue; // the one the list is in
                var n: usize = 0;
                for (panes.items) |p| {
                    if (std.mem.eql(u8, p.window_id, w.id)) n += 1;
                }
                if (w.once) {
                    add(.{ .kind = .window, .title = onceTitle(w.name), .detail = fmt("one-time · open here · {d} terminal{s}", .{ n, if (n == 1) "" else "s" }), .cmd = fmt("window {d}", .{w.n}) });
                    continue;
                }
                const t = takes(w, orphans_own);
                if (t) orphans_own = false;
                add(.{
                    .kind = .window,
                    .title = w.name,
                    .detail = fmt("open here · {d} session{s}{s}{s}", .{ n, if (n == 1) "" else "s", if (t) " · + " else "", if (t) orphans_text else "" }),
                    .hint = ago(w.at),
                    .cmd = if (t) orphans_cmd else fmt("window {d}", .{w.n}),
                });
            } else {
                const t = takes(w, orphans_own);
                if (t) orphans_own = false;
                add(.{
                    .kind = .window,
                    .title = w.name,
                    .detail = if (t) fmt("{s} · + {s}", .{ w.rest, orphans_text }) else w.rest,
                    .hint = ago(w.at),
                    .cmd = if (t) orphans_cmd else fmt("open-window {s}", .{w.id}),
                });
            }
        }
        if (orphans_own) add(.{ .kind = .window, .title = "orphans", .detail = orphans_text, .cmd = orphans_cmd });
        return true;
    }

    // What can be done.
    if (update_item) |it_| add(it_);
    add(.{ .kind = .action, .title = "New tab", .cmd = "new-tab" });
    add(.{ .kind = .action, .title = "Split right", .cmd = "split right" });
    add(.{ .kind = .action, .title = "Split down", .cmd = "split down" });
    add(.{ .kind = .action, .title = "Zoom pane", .detail = "on / off", .alias = "maximize unzoom", .cmd = "zoom" });
    add(.{ .kind = .action, .title = "Close tab", .detail = if (here_once) "ends what runs in it" else "ends its sessions", .cmd = "close-tab" });
    add(.{ .kind = .action, .title = "New window...", .cmd = "new-window", .ask = "Name of the new window (empty: window N)", .ask_empty = true });
    add(.{ .kind = .action, .title = "New one-time window...", .detail = "no session behind it: what runs in it ends when it closes", .alias = "once temporary", .cmd = "new-window --once", .ask = "Name of the one-time window (empty: none)", .ask_empty = true });
    add(.{ .kind = .action, .title = "Rename this window...", .cmd = "rename-window", .ask = "New name" });
    add(.{ .kind = .action, .title = "Rename this tab...", .cmd = "rename-tab", .ask = "Name of the tab (empty: what its terminal shows)", .ask_empty = true });
    if (here_once) {
        // A one-time window: its terminals stay in it, it is in no list,
        // and closing it is what ends them.
        add(.{ .kind = .action, .title = "Close this window", .detail = "one-time: ends what runs in it", .cmd = "close-window" });
    } else {
        add(.{ .kind = .action, .title = "Move tab to new window", .cmd = "move-tab new" });
        for (windows.items) |w| {
            if (!w.open or w.rest.len > 0 or w.once) continue;
            add(.{ .kind = .action, .title = fmt("Move tab to window {s}", .{w.name}), .cmd = fmt("move-tab {d}", .{w.n}) });
        }
        add(.{ .kind = .action, .title = "Move this window up in the list", .alias = "order reorder", .cmd = "move-window up" });
        add(.{ .kind = .action, .title = "Move this window down in the list", .alias = "order reorder", .cmd = "move-window down" });
        add(.{ .kind = .action, .title = "Close this window", .detail = "sessions keep running", .cmd = "close-window" });
        add(.{
            .kind = .action,
            .title = "Delete this window...",
            .detail = "ends its sessions",
            .alias = "remove",
            .cmd = "delete-window",
            .confirm = fmt("Delete \"{s}\" and end its {d} session{s}?", .{ here_name, here_sessions, if (here_sessions == 1) "" else "s" }),
        });
    }
    add(.{ .kind = .action, .title = "Rename workspace...", .detail = workspace, .cmd = "rename-workspace", .ask = "Workspace name" });
    if (shared) {
        add(.{ .kind = .action, .title = "Copy workspace UUID", .detail = "to open it on another machine", .alias = "share sharing", .cmd = "share", .show = true });
        add(.{ .kind = .action, .title = "Stop sharing on this machine", .alias = "unshare", .cmd = "unshare" });
    } else {
        add(.{ .kind = .action, .title = "Share this workspace", .detail = "layout goes to the relays, encrypted", .alias = "sharing uuid", .cmd = "share", .show = true });
    }
    if (n_once > 0) {
        add(.{ .kind = .action, .title = "Quit teleportty-wl", .detail = "sessions keep running; one-time terminals end", .alias = "exit", .hint = keys.get("quit") orelse "", .cmd = "quit --force", .confirm = onceQuestion("Quit") });
    } else {
        add(.{ .kind = .action, .title = "Quit teleportty-wl", .detail = "sessions keep running", .alias = "exit", .cmd = "quit" });
    }

    // The sessions that rang the bell and wait.
    for (panes.items) |p| {
        if (!p.waiting) continue;
        const local = std.mem.eql(u8, p.host, hostname);
        const where = fmt("{s}{s}{s} · tab {s}{s}", .{
            if (local) "" else p.host, if (local) "" else " · ", p.window, p.tab, if (p.here) " · here" else "",
        });
        add(.{
            .kind = .pane,
            .title = paneName(p.session, p.title),
            // (what the program says it waits for comes first)
            .detail = if (p.msg.len > 0) fmt("{s} · {s}", .{ p.msg, where }) else if (p.title.len > 0 and !std.mem.eql(u8, p.title, paneName(p.session, p.title))) fmt("{s} · {s}", .{ p.title, where }) else where,
            .alias = p.host,
            .hint = ago(p.at),
            .cmd = fmt("goto {s} {s}", .{ p.host, p.session }),
            .waiting = true,
        });
    }

    addHost(hostname);
    for (panes.items) |p| addHost(p.host);
    for (machines.items) |m| addHost(m);
    sshHosts();
    for (hosts.items) |h| {
        const here = std.mem.eql(u8, h, hostname);
        add(.{ .kind = .host, .title = fmt("New session on {s}", .{h}), .detail = if (here) "this machine" else "over ssh", .cmd = fmt("open {s}", .{h}) });
    }
    add(.{ .kind = .host, .title = "Connect to machine...", .detail = "a new session there; the machine joins the workspace's list", .cmd = "connect", .ask = "Machine (a name ssh knows, or user@host)" });
    for (machines.items) |m| {
        add(.{ .kind = .action, .title = fmt("Forget machine {s}", .{m}), .detail = "off the workspace's list; its panes stay", .cmd = fmt("forget-machine {s}", .{m}) });
    }

    for (windows.items) |w| {
        if (w.open) {
            if (w.rest.len > 0) continue; // the one we are in
            // (found by what it holds as well)
            var held: std.ArrayList(u8) = .empty;
            for (panes.items) |p| {
                if (!std.mem.eql(u8, p.window_id, w.id)) continue;
                if (held.items.len > 0) held.appendSlice(arena, ", ") catch {};
                if (!std.mem.eql(u8, p.host, hostname)) held.print(arena, "{s}:", .{p.host}) catch {};
                held.appendSlice(arena, paneName(p.session, p.title)) catch {};
            }
            const t = takes(w, orphans_own);
            if (t) orphans_own = false;
            add(.{
                .kind = .window,
                .title = if (w.once) onceTitle(w.name) else w.name,
                .detail = fmt("go to {s}window · {s}{s}{s}", .{ if (w.once) "one-time " else "", held.items, if (t) " · + " else "", if (t) orphans_text else "" }),
                .hint = ago(w.at),
                .cmd = if (t) orphans_cmd else fmt("window {d}", .{w.n}),
            });
        } else {
            const t = takes(w, orphans_own);
            if (t) orphans_own = false;
            add(.{
                .kind = .window,
                .title = w.name,
                .detail = fmt("open closed window · {s}{s}{s}", .{ w.rest, if (t) " · + " else "", if (t) orphans_text else "" }),
                .hint = ago(w.at),
                .cmd = if (t) orphans_cmd else fmt("open-window {s}", .{w.id}),
            });
        }
    }
    if (orphans_own) add(.{ .kind = .window, .title = "orphans", .detail = orphans_text, .alias = "sessions not shown", .cmd = orphans_cmd });
    for (windows.items) |w| {
        if (w.open) continue;
        add(.{
            .kind = .window,
            .title = fmt("Delete closed window {s}...", .{w.name}),
            .detail = fmt("ends {s}", .{w.rest}),
            .alias = "remove",
            .cmd = fmt("delete-closed {s}", .{w.id}),
            .confirm = fmt("Delete \"{s}\" and end {s}?", .{ w.name, w.rest }),
        });
    }
    return true;
}

// ---------------------------------------------------------------- finding

/// How many columns a character takes.
fn width(cp: u21) usize {
    if (cp < 0x20 or cp == 0x7f) return 0;
    if (cp < 0x300) return 1;
    if ((cp >= 0x300 and cp <= 0x36f) or (cp >= 0x200b and cp <= 0x200f) or (cp >= 0xfe00 and cp <= 0xfe0f)) return 0;
    if ((cp >= 0x1100 and cp <= 0x115f) or (cp >= 0x2e80 and cp <= 0xa4cf) or (cp >= 0xac00 and cp <= 0xd7a3) or
        (cp >= 0xf900 and cp <= 0xfaff) or (cp >= 0xfe30 and cp <= 0xfe4f) or (cp >= 0xff00 and cp <= 0xff60) or
        (cp >= 0xffe0 and cp <= 0xffe6) or (cp >= 0x1f300 and cp <= 0x1faff) or (cp >= 0x20000 and cp <= 0x3fffd)) return 2;
    return 1;
}

fn textWidth(text: []const u8) usize {
    var w: usize = 0;
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    while (it.nextCodepoint()) |cp| w += width(cp);
    return w;
}

fn lower(cp: u21) u21 {
    return if (cp >= 'A' and cp <= 'Z') cp + 32 else cp;
}

/// Are the characters of WORD in TEXT, in this order? How well (more is
/// better): runs and beginnings of words count. HITS gets where they are.
fn find(word: []const u8, text: []const u8, hits: ?*Item) ?i32 {
    var wi = std.unicode.Utf8View.initUnchecked(word).iterator();
    var ti = std.unicode.Utf8View.initUnchecked(text).iterator();
    var score: i32 = 0;
    var pos: u16 = 0;
    var last: ?u16 = null;
    var prev: u21 = ' ';
    while (wi.nextCodepoint()) |wc| {
        const want = lower(wc);
        while (true) {
            const tc = ti.nextCodepoint() orelse return null;
            const at = pos;
            pos += 1;
            const start = prev == ' ' or prev == '-' or prev == '_' or prev == '.' or prev == '/';
            prev = tc;
            if (lower(tc) != want) continue;
            score += 10;
            if (last != null and last.? + 1 == at) score += 15 else if (last != null) score -= @min(8, @as(i32, at - last.? - 1));
            if (start) score += 20;
            if (last == null) score -= @min(10, @as(i32, at));
            last = at;
            if (hits) |h| if (h.nhits < h.hits.len) {
                h.hits[h.nhits] = at;
                h.nhits += 1;
            };
            break;
        }
    }
    return score;
}

/// Does what is typed find ITEM? Every word of it must be somewhere in it.
fn matches(item: *Item, typed: []const u8) bool {
    item.score = 0;
    item.nhits = 0;
    var words = std.mem.tokenizeScalar(u8, typed, ' ');
    while (words.next()) |word| {
        if (find(word, item.title, item)) |s| {
            item.score += s + 30;
        } else if (find(word, item.detail, null) orelse find(word, item.alias, null)) |s| {
            item.score += s;
        } else return false;
    }
    if (item.waiting) item.score += 5;
    return true;
}

fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    }
    return true;
}

/// The rows for what is typed now.
fn filter() void {
    rows.clearRetainingCapacity();
    // (the offer of a new session is made anew each time)
    while (items.items.len > 0 and items.items[items.items.len - 1].kind == .new) _ = items.pop();
    const typed = std.mem.trim(u8, query.items, " ");

    if (typed.len == 0) {
        const sections = [_]struct { []const u8, Kind, bool }{
            .{ "Waiting for you", .pane, true }, .{ "Actions", .action, false },
            .{ "Windows", .window, false }, .{ "Machines", .host, false },
        };
        for (sections) |s| {
            var first = true;
            for (items.items, 0..) |*item, i| {
                item.nhits = 0;
                if (item.kind != s[1] or (s[1] == .pane and item.waiting != s[2])) continue;
                if (first) {
                    if (rows.items.len > 0) rows.append(arena, .gap) catch {};
                    rows.append(arena, .{ .heading = s[0] }) catch {};
                }
                first = false;
                rows.append(arena, .{ .item = i }) catch {};
            }
        }
    } else {
        var found: std.ArrayList(usize) = .empty;
        defer found.deinit(gpa);
        for (items.items, 0..) |*item, i| {
            if (matches(item, typed)) found.append(gpa, i) catch {};
        }
        std.mem.sort(usize, found.items, {}, struct {
            fn better(_: void, a: usize, b: usize) bool {
                return items.items[a].score > items.items[b].score;
            }
        }.better);
        for (found.items) |i| rows.append(arena, .{ .item = i }) catch {};

        // `HOST NAME`: a new session of that name there.
        var words = std.mem.tokenizeScalar(u8, typed, ' ');
        const host = words.next() orelse "";
        const name = words.next() orelse "";
        var known = false;
        for (hosts.items) |h| known = known or std.mem.eql(u8, h, host);
        if (known and validName(name) and words.next() == null) {
            items.append(arena, .{
                .kind = .new,
                .title = fmt("New session {s} on {s}", .{ name, host }),
                .cmd = fmt("open {s} {s}", .{ host, name }),
            }) catch {};
            rows.append(arena, .{ .item = items.items.len - 1 }) catch {};
        }
    }
    sel = 0;
    top = 0;
    step(0);
}

/// Move the selection by D rows, over the headings.
fn step(d: i32) void {
    const n = rows.items.len;
    if (n == 0) return;
    var i: i64 = @as(i64, @intCast(@min(sel, n - 1))) + d;
    const dir: i64 = if (d < 0) -1 else 1;
    var tries: usize = 0;
    while (tries < n + 1) : (tries += 1) {
        if (i < 0) i = @as(i64, @intCast(n)) - 1;
        if (i >= n) i = 0;
        if (rows.items[@intCast(i)] == .item) break;
        i += dir;
    }
    sel = @intCast(@max(0, @min(i, @as(i64, @intCast(n)) - 1)));
}

// ---------------------------------------------------------------- drawing

var out: std.ArrayList(u8) = .empty;

fn put(comptime f: []const u8, args: anytype) void {
    out.print(gpa, f, args) catch {};
}

fn fg(c: Rgb) void {
    put("\x1b[38;2;{d};{d};{d}m", .{ c.r, c.g, c.b });
}

fn bg(c: Rgb) void {
    put("\x1b[48;2;{d};{d};{d}m", .{ c.r, c.g, c.b });
}

/// TEXT in at most ROOM columns ("…" where it is cut). The columns used.
/// With ITEM: the characters that were typed stand out.
fn clip(text: []const u8, room: usize, base: Rgb, item: ?*const Item) usize {
    const whole = textWidth(text) <= room;
    var used: usize = 0;
    var n: u16 = 0;
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    while (it.nextCodepointSlice()) |cp| : (n += 1) {
        const w = width(std.unicode.utf8Decode(cp) catch ' ');
        if (used + w > room or (!whole and used + w > room -| 1)) {
            if (used < room) {
                out.appendSlice(gpa, "…") catch {};
                used += 1;
            }
            break;
        }
        const hit = if (item) |i| std.mem.indexOfScalar(u16, i.hits[0..i.nhits], n) != null else false;
        if (hit) {
            fg(c_accent);
            out.appendSlice(gpa, "\x1b[1m") catch {};
        }
        out.appendSlice(gpa, cp) catch {};
        if (hit) {
            out.appendSlice(gpa, "\x1b[22m") catch {};
            fg(base);
        }
        used += w;
    }
    return used;
}

fn draw() void {
    var ws: std.posix.winsize = undefined;
    if (std.c.ioctl(1, std.c.T.IOCGWINSZ, &ws) == 0 and ws.col > 0 and ws.row > 0) {
        cols = ws.col;
        lines = ws.row;
    }
    out.clearRetainingCapacity();
    // (all at once: the terminal shows nothing half drawn)
    put("\x1b[?2026h\x1b[?25l\x1b[0m", .{});

    // The field.
    const prompt: []const u8 = if (asking) |a| (a.ask orelse a.confirm orelse "") else "";
    put("\x1b[1;1H\x1b[2K ", .{});
    fg(c_accent);
    if (prompt.len > 0) put("{s} ", .{prompt});
    put("❯ ", .{});
    const field_x = 1 + (if (prompt.len > 0) textWidth(prompt) + 1 else 0) + 2;
    if (query.items.len == 0 and asking == null) {
        fg(c_dim);
        _ = clip(if (list_mode) "Open a window of this workspace, or a new one" else "Search actions, windows, machines", cols -| (field_x + 1), c_dim, null);
    } else {
        fg(c_fg);
        _ = clip(query.items, cols -| (field_x + 1), c_fg, null);
    }
    put("\x1b[2;1H\x1b[2K", .{});
    fg(c_line);
    for (0..cols) |_| out.appendSlice(gpa, "─") catch {};

    // The list.
    const first_line = 3;
    const room = lines -| (first_line + 1);
    if (sel < top) top = sel;
    if (sel >= top + room) top = sel + 1 - room;
    // (a heading just above the selection comes along)
    if (top > 0 and top == sel and rows.items[sel - 1] == .heading) top -= 1;
    for (0..room) |k| {
        put("\x1b[{d};1H\x1b[0m\x1b[2K", .{first_line + k});
        if (asking != null) continue;
        const ri = top + k;
        if (ri >= rows.items.len) continue;
        switch (rows.items[ri]) {
            .gap => {},
            .heading => |h| {
                fg(c_dim);
                put("  {s}", .{h});
            },
            .item => |ii| {
                const item = &items.items[ii];
                const chosen = ri == sel;
                if (chosen) {
                    bg(c_sel);
                    put("\x1b[2K", .{});
                    fg(c_accent);
                    put("▌ ", .{});
                } else put("  ", .{});
                var x: usize = 2;
                if (item.waiting) {
                    fg(c_bell);
                    put("● ", .{});
                    x += 2;
                }
                const hint_w = textWidth(item.hint);
                const right = cols -| (hint_w + 2);
                fg(c_fg);
                x += clip(item.title, right -| (x + 1), c_fg, item);
                if (item.detail.len > 0 and x + 6 < right) {
                    fg(c_dim);
                    put("  ", .{});
                    x += 2;
                    x += clip(item.detail, right -| (x + 1), c_dim, null);
                }
                if (hint_w > 0 and cols > hint_w + 2) {
                    put("\x1b[{d};{d}H", .{ first_line + k, cols - hint_w });
                    fg(c_dim);
                    put("{s}", .{item.hint});
                }
            },
        }
    }
    if (asking == null and rows.items.len == 0) {
        put("\x1b[{d};1H", .{first_line});
        fg(c_dim);
        put("  Nothing found", .{});
    }

    // The foot.
    put("\x1b[{d};1H\x1b[0m\x1b[2K ", .{lines});
    if (message.len > 0) {
        fg(c_bell);
        _ = clip(message, cols -| 2, c_bell, null);
    } else {
        fg(c_dim);
        const used = clip(if (asking != null) "Enter confirm   Esc back" else "↑↓ select   Enter run   Esc close", cols -| 2, c_dim, null);
        // At the right: which workspace this is.
        const tag = if (workspace.len > 0 and is_shared) fmt("{s} · shared", .{workspace}) else if (is_shared) "shared" else workspace;
        const tw = textWidth(tag);
        if (tw > 0 and used + tw + 6 < cols) {
            put("\x1b[{d};{d}H", .{ lines, cols - tw });
            _ = clip(tag, tw, c_dim, null);
        }
    }

    put("\x1b[0m\x1b[1;{d}H\x1b[6 q\x1b[?25h\x1b[?2026l", .{field_x + 1 + textWidth(query.items[0..cursor])});
    _ = std.c.write(1, out.items.ptr, out.items.len);
}

// ---------------------------------------------------------------- doing

var saved: Termios = .{};

fn leave(code: u8) noreturn {
    const bye = "\x1b[?1003l\x1b[?1006l\x1b[?1000l\x1b[0 q\x1b[?25h\x1b[?1049l";
    _ = std.c.write(1, bye.ptr, bye.len);
    _ = tcsetattr(0, 0, &saved);
    std.process.exit(code);
}

/// Do what ITEM is for. Only comes back if that did not work.
fn run(item: Item, extra: []const u8) void {
    const line = if (extra.len > 0) fmt("{s} {s}", .{ item.cmd, extra }) else item.cmd;
    const reply = ask(line) orelse {
        message = "teleportty-wl does not answer";
        return;
    };
    const answer = std.mem.trim(u8, reply, " \r\n");
    if (std.mem.startsWith(u8, answer, "error")) {
        message = fmt("That did not work ({s})", .{answer});
        return;
    }
    if (item.show and answer.len > 0 and answer.len < 200) {
        // To the clipboard (OSC 52), and stay so that it can be read.
        var b64: [300]u8 = undefined;
        const enc = std.base64.standard.Encoder.encode(&b64, answer);
        const seq = fmt("\x1b]52;c;{s}\x07", .{enc});
        _ = std.c.write(1, seq.ptr, seq.len);
        message = fmt("Copied to the clipboard: {s}", .{answer});
        asking = null;
        return;
    }
    leave(0);
}

fn activate() void {
    message = "";
    if (asking) |item| {
        const typed = std.mem.trim(u8, query.items, " ");
        if (item.ask == null) run(item, "") else if (typed.len > 0 or item.ask_empty) run(item, typed);
        return;
    }
    if (sel >= rows.items.len or rows.items[sel] != .item) return;
    const item = items.items[rows.items[sel].item];
    if (item.ask != null or item.confirm != null) {
        asking = item;
        query.clearRetainingCapacity();
        cursor = 0;
        return;
    }
    run(item, "");
}

fn cancel() void {
    if (asking == null) leave(0);
    asking = null;
    message = "";
    query.clearRetainingCapacity();
    cursor = 0;
    filter();
}

/// The start of the character before byte I of the field.
fn before(i: usize) usize {
    var j = i;
    while (j > 0) {
        j -= 1;
        if (query.items[j] & 0xc0 != 0x80) break;
    }
    return j;
}

fn after(i: usize) usize {
    var j = i;
    while (j < query.items.len) {
        j += 1;
        if (j == query.items.len or query.items[j] & 0xc0 != 0x80) break;
    }
    return j;
}

fn erase(from: usize, to: usize) void {
    if (from >= to) return;
    query.replaceRange(gpa, from, to - from, "") catch return;
    cursor = from;
    if (asking == null) filter();
}

/// What Ctrl+W, U, K, Alt+D, Alt+Backspace took last; Ctrl+Y puts it back.
var killed: std.ArrayList(u8) = .empty;

fn kill(from: usize, to: usize) void {
    if (from >= to) return;
    killed.clearRetainingCapacity();
    killed.appendSlice(gpa, query.items[from..to]) catch {};
    erase(from, to);
}

fn isWord(b: u8) bool {
    return b >= 0x80 or std.ascii.isAlphanumeric(b);
}

fn wordBack(i: usize) usize {
    var j = i;
    while (j > 0 and !isWord(query.items[j - 1])) j -= 1;
    while (j > 0 and isWord(query.items[j - 1])) j -= 1;
    return j;
}

fn wordOn(i: usize) usize {
    var j = i;
    while (j < query.items.len and !isWord(query.items[j])) j += 1;
    while (j < query.items.len and isWord(query.items[j])) j += 1;
    return j;
}

fn insert(text: []const u8) void {
    // (a question that only wants a yes takes no text)
    if (asking) |a| if (a.ask == null) return;
    query.insertSlice(gpa, cursor, text) catch return;
    cursor += text.len;
    if (asking == null) filter();
}

/// The row of the list at line Y of the screen (from 1), if it is a thing.
fn rowAt(y: usize) ?usize {
    if (asking != null or y < 3 or y + 1 > lines) return null;
    const ri = top + (y - 3);
    if (ri >= rows.items.len or rows.items[ri] != .item) return null;
    return ri;
}

/// More input within MS?
fn waitInput(ms: c_int) bool {
    var fds = [_]std.c.pollfd{.{ .fd = 0, .events = std.c.POLL.IN, .revents = 0 }};
    return std.c.poll(&fds, 1, ms) > 0;
}

fn readByte() ?u8 {
    var b: [1]u8 = undefined;
    return if (std.c.read(0, &b, 1) == 1) b[0] else null;
}

/// What follows an ESC: a key, or the mouse.
fn escape() void {
    // Nothing follows: it was the key itself.
    if (!waitInput(25)) return cancel();
    const intro = readByte() orelse return;
    switch (intro) {
        // Alt with a key: by words.
        'b' => cursor = wordBack(cursor),
        'f' => cursor = wordOn(cursor),
        'd' => kill(cursor, wordOn(cursor)),
        0x7f, 0x08 => kill(wordBack(cursor), cursor),
        else => {},
    }
    if (intro == ']') return oscReply();
    if (intro != '[' and intro != 'O') return;
    var params: [32]u8 = undefined;
    var n: usize = 0;
    var final: u8 = 0;
    while (waitInput(25)) {
        const b = readByte() orelse return;
        if (b >= 0x40 and b <= 0x7e) {
            final = b;
            break;
        }
        if (n < params.len) {
            params[n] = b;
            n += 1;
        }
    }
    const p = params[0..n];
    const room: i32 = @intCast(@max(1, lines -| 5));
    if (p.len > 0 and p[0] == '<' and (final == 'M' or final == 'm')) {
        var it = std.mem.splitScalar(u8, p[1..], ';');
        const b = std.fmt.parseInt(u32, it.next() orelse "", 10) catch return;
        _ = it.next();
        const y = std.fmt.parseInt(usize, it.next() orelse "", 10) catch return;
        if (b & 64 != 0) return step(if (b & 1 != 0) 1 else -1);
        if (b & 0x43 == 1) {
            // The middle button: paste the primary selection. The terminal
            // gives the click to us (we asked for the mouse), so it is asked
            // for the selection (OSC 52); the answer comes as input.
            const want = "\x1b]52;p;?\x1b\\";
            if (final == 'M' and b & 32 == 0) _ = std.c.write(1, want.ptr, want.len);
            return;
        }
        const row = rowAt(y) orelse return;
        sel = row;
        // The left button, let go over a thing: that one.
        if (final == 'm' and b & 0x23 == 0) activate();
        return;
    }
    switch (final) {
        'A' => step(-1),
        'B' => step(1),
        'C' => cursor = after(cursor),
        'D' => cursor = before(cursor),
        'H' => cursor = 0,
        'F' => cursor = query.items.len,
        'Z' => step(-1),
        '~' => {
            if (std.mem.eql(u8, p, "5")) step(-room);
            if (std.mem.eql(u8, p, "6")) step(room);
            if (std.mem.eql(u8, p, "3")) erase(cursor, after(cursor));
            if (std.mem.eql(u8, p, "1") or std.mem.eql(u8, p, "7")) cursor = 0;
            if (std.mem.eql(u8, p, "4") or std.mem.eql(u8, p, "8")) cursor = query.items.len;
        },
        else => {},
    }
}

/// The terminal's answer to a question about a selection (OSC 52): its text
/// goes in at the cursor, as one line.
fn oscReply() void {
    var buf: [8192]u8 = undefined;
    var n: usize = 0;
    while (waitInput(50)) {
        const b = readByte() orelse return;
        if (b == 0x07) break;
        if (b == '\\' and n > 0 and buf[n - 1] == 0x1b) {
            n -= 1;
            break;
        }
        // (too long: not taken at all)
        if (n == buf.len) {
            while (waitInput(50)) if ((readByte() orelse return) == 0x07) return;
            return;
        }
        buf[n] = b;
        n += 1;
    }
    var it = std.mem.splitScalar(u8, buf[0..n], ';');
    if (!std.mem.eql(u8, it.next() orelse "", "52")) return;
    _ = it.next();
    const b64 = it.next() orelse return;
    var text: [6144]u8 = undefined;
    const dec = std.base64.standard.Decoder;
    const len = dec.calcSizeForSlice(b64) catch return;
    if (len > text.len) return;
    dec.decode(text[0..len], b64) catch return;
    // one line: what ends a line becomes a space, other control characters go
    var kept: usize = 0;
    for (text[0..len]) |c| {
        if (c == '\n' or c == '\t') {
            text[kept] = ' ';
            kept += 1;
        } else if (c >= 0x20 and c != 0x7f) {
            text[kept] = c;
            kept += 1;
        }
    }
    const clean = std.mem.trim(u8, text[0..kept], " ");
    if (clean.len > 0 and std.unicode.utf8ValidateSlice(clean)) insert(clean);
}

fn key(b: u8) void {
    switch (b) {
        0x1b => escape(),
        '\r', '\n' => activate(),
        0x03, 0x07 => cancel(),
        0x7f, 0x08 => erase(before(cursor), cursor),
        0x15 => kill(0, cursor),
        0x0b => kill(cursor, query.items.len),
        0x19 => insert(killed.items),
        0x02 => cursor = before(cursor),
        0x06 => cursor = after(cursor),
        // Ctrl+D: the character under the cursor; in an empty field, leave.
        0x04 => if (query.items.len == 0) cancel() else erase(cursor, after(cursor)),
        0x14 => {
            // Ctrl+T: swap the two characters at the cursor.
            const end = if (cursor == query.items.len) cursor else after(cursor);
            const mid = before(end);
            const first = before(mid);
            if (mid > first and end > mid) {
                var tmp: [8]u8 = undefined;
                const a = query.items[first..mid];
                const b2 = query.items[mid..end];
                if (a.len + b2.len <= tmp.len) {
                    @memcpy(tmp[0..b2.len], b2);
                    @memcpy(tmp[b2.len..][0..a.len], a);
                    @memcpy(query.items[first..end], tmp[0 .. a.len + b2.len]);
                    cursor = end;
                    if (asking == null) filter();
                }
            }
        },
        0x17 => {
            var i = cursor;
            while (i > 0 and query.items[i - 1] == ' ') i -= 1;
            while (i > 0 and query.items[i - 1] != ' ') i -= 1;
            kill(i, cursor);
        },
        0x01 => cursor = 0,
        0x05 => cursor = query.items.len,
        0x0e, '\t' => step(1),
        0x10 => step(-1),
        else => {
            if (b < 0x20) return;
            // One character, however many bytes it has.
            var buf: [4]u8 = .{ b, 0, 0, 0 };
            const n: usize = std.unicode.utf8ByteSequenceLength(b) catch return;
            for (1..n) |i| buf[i] = readByte() orelse return;
            if (!std.unicode.utf8ValidateSlice(buf[0..n])) return;
            insert(buf[0..n]);
        },
    }
}

pub fn main(path: []const u8, start: []const u8) noreturn {
    socket_path = path;
    if (tcgetattr(0, &saved) != 0) {
        std.debug.print("teleportty-wl palette: it is opened by teleportty-wl (Ctrl+Shift+P), in a terminal of its own\n", .{});
        std.process.exit(2);
    }
    list_mode = std.mem.eql(u8, start, "@windows");
    if (!load()) {
        std.debug.print("teleportty-wl palette: no running teleportty-wl at {s}\n", .{path});
        std.process.exit(1);
    }
    var raw = saved;
    cfmakeraw(&raw);
    _ = tcsetattr(0, 0, &raw);
    // Its own screen; the mouse, with where it is.
    const hello = "\x1b[?1049h\x1b[?1000h\x1b[?1003h\x1b[?1006h";
    _ = std.c.write(1, hello.ptr, hello.len);

    filter();
    if (start.len > 1 and start[0] == '?') {
        // Opened for a choice among some of the things: as if typed.
        insert(start[1..]);
    } else if (start.len > 0) {
        // Opened for one thing that has a question: at that question.
        for (items.items) |it| {
            if (std.mem.eql(u8, it.cmd, start) and (it.ask != null or it.confirm != null)) {
                asking = it;
                break;
            }
        } else if (n_once > 0 and std.mem.eql(u8, start, "restart --force")) {
            // (a restart asked for from outside, with no update behind it)
            asking = .{ .kind = .action, .title = "Restart teleportty-wl", .cmd = start, .confirm = onceQuestion("Restart") };
        }
    }
    while (true) {
        draw();
        const b = readByte() orelse leave(0);
        key(b);
        // What has come meanwhile (a paste, the mouse on its way), before drawing again.
        while (waitInput(0)) key(readByte() orelse leave(0));
    }
}
