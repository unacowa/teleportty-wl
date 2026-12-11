//! Settings: `~/.config/teleportty/config.toml` (TELEPORTTY_CONFIG names
//! another file), the same file and the same entries as the earlier teleportty,
//! as far as they apply here. Read once at start. A line that cannot be used is
//! skipped with a note on stderr; nothing here stops the start.

const std = @import("std");
const Rgb = @import("text.zig").Rgb;

const gpa = std.heap.c_allocator;

pub const Theme = struct {
    background: ?Rgb = null,
    foreground: ?Rgb = null,
    accent: ?Rgb = null,
    /// The colour of one-time windows ([theme] once; no theme file names one).
    once: ?Rgb = null,
    cursor: ?Rgb = null,
    cursor_text: ?Rgb = null,
    selection_bg: ?Rgb = null,
    selection_fg: ?Rgb = null,
    palette: [16]?Rgb = @splat(null),
};

pub const Key = struct { key: []const u8, action: []const u8 };

pub const Config = struct {
    ui_font_family: ?[]const u8 = null,
    ui_font_size: ?f32 = null,
    /// What a new session runs instead of the login shell.
    command: std.ArrayList([]const u8) = .empty,
    /// Panes on other machines: connect again by themselves; start ssh
    /// with options that notice a dead link in about ten seconds.
    ssh_reconnect: bool = true,
    ssh_keepalive: bool = true,
    /// Read what programs report about themselves (OSC 7501, OSC 9;4).
    program_status: bool = true,
    /// Whether a tab's mark fades in and out when it comes (and for as long
    /// as a program waits for an answer).
    blink: bool = true,
    /// Whether a tab tells by itself, in a callout under it, what the
    /// program in it calls for.
    callout: bool = true,
    /// How a session is attached to, ended and listed: shell command lines,
    /// `{name}` being the session's name. zmx by default; an empty `kill`
    /// or `list` means there is no such thing.
    session_attach: []const u8 = "zmx attach {name}",
    session_kill: []const u8 = "zmx kill {name}",
    session_list: []const u8 = "zmx ls --short",
    /// Look for a newer release now and then.
    update_check: bool = true,
    /// A start shows the list of the workspace's windows (else it opens the
    /// windows that were open when it was left).
    start_list: bool = true,
    /// The relays a shared workspace is kept on, instead of the built-in list.
    relays: std.ArrayList([]const u8) = .empty,
    theme: Theme = .{},
    inactive_opacity: f32 = 0.72,
    /// Ask the desktop to blur what is behind the window ([theme] blur),
    /// for terminals that foot.ini makes translucent.
    blur: bool = false,
    scale: ?f32 = null,
    xkb_layout: ?[:0]const u8 = null,
    xkb_variant: ?[:0]const u8 = null,
    xkb_options: ?[:0]const u8 = null,
    xkb_model: ?[:0]const u8 = null,
    fcitx5: bool = true,
    keys: std.ArrayList(Key) = .empty,

    path: []const u8 = "",

    fn note(cfg: *const Config, line_no: usize, comptime fmt: []const u8, args: anytype) void {
        std.debug.print("teleportty-wl: {s}:{d}: ", .{ cfg.path, line_no });
        std.debug.print(fmt ++ "\n", args);
    }
};

fn getenv(name: [*:0]const u8) ?[]const u8 {
    const v = std.c.getenv(name) orelse return null;
    return std.mem.span(v);
}

fn readFile(path: []const u8) ?[]u8 {
    var buf: [1024]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return null;
    const fd = std.c.open(z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return null;
    defer _ = std.c.close(fd);
    var data: std.ArrayList(u8) = .empty;
    var chunk: [4096]u8 = undefined;
    while (data.items.len < 1024 * 1024) {
        const r = std.c.read(fd, &chunk, chunk.len);
        if (r <= 0) break;
        data.appendSlice(gpa, chunk[0..@intCast(r)]) catch return null;
    }
    return data.toOwnedSlice(gpa) catch null;
}

fn configHome(buf: []u8) ?[]const u8 {
    if (getenv("XDG_CONFIG_HOME")) |d| return d;
    return std.fmt.bufPrint(buf, "{s}/.config", .{getenv("HOME") orelse return null}) catch null;
}

pub fn parseHex(s: []const u8) ?Rgb {
    const h = if (s.len > 0 and s[0] == '#') s[1..] else s;
    if (h.len != 6) return null;
    return Rgb.hex(std.fmt.parseInt(u24, h, 16) catch return null);
}

const Value = union(enum) {
    string: []const u8,
    number: f64,
    boolean: bool,
    list: []const []const u8,
};

/// `"text"` at the start of S: the text (escapes \" and \\ only) and what follows.
fn quoted(s: []const u8) ?struct { text: []const u8, rest: []const u8 } {
    if (s.len == 0 or s[0] != '"') return null;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 1;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\' and i + 1 < s.len) {
            i += 1;
            out.append(gpa, s[i]) catch return null;
        } else if (s[i] == '"') {
            return .{ .text = out.toOwnedSlice(gpa) catch return null, .rest = s[i + 1 ..] };
        } else out.append(gpa, s[i]) catch return null;
    }
    return null;
}

fn parseValue(raw: []const u8) ?Value {
    const s = std.mem.trim(u8, raw, " \t");
    if (s.len == 0) return null;
    if (s[0] == '"') {
        const q = quoted(s) orelse return null;
        return .{ .string = q.text };
    }
    if (s[0] == '[') {
        var items: std.ArrayList([]const u8) = .empty;
        var rest = std.mem.trim(u8, s[1..], " \t");
        while (rest.len > 0 and rest[0] != ']') {
            const q = quoted(rest) orelse return null;
            items.append(gpa, q.text) catch return null;
            rest = std.mem.trim(u8, q.rest, " \t,");
        }
        return .{ .list = items.toOwnedSlice(gpa) catch return null };
    }
    const bare = std.mem.trim(u8, if (std.mem.indexOfScalar(u8, s, '#')) |i| s[0..i] else s, " \t");
    if (std.mem.eql(u8, bare, "true")) return .{ .boolean = true };
    if (std.mem.eql(u8, bare, "false")) return .{ .boolean = false };
    return .{ .number = std.fmt.parseFloat(f64, bare) catch return null };
}

fn dupZ(s: []const u8) ?[:0]const u8 {
    return gpa.dupeSentinel(u8, s, 0) catch null;
}

pub fn load() Config {
    var cfg: Config = .{};
    var home_buf: [512]u8 = undefined;
    var path_buf: [600]u8 = undefined;
    const path = getenv("TELEPORTTY_CONFIG") orelse blk: {
        const home = configHome(&home_buf) orelse return cfg;
        break :blk std.fmt.bufPrint(&path_buf, "{s}/teleportty/config.toml", .{home}) catch return cfg;
    };
    cfg.path = gpa.dupe(u8, path) catch return cfg;
    const data = readFile(path) orelse return cfg;

    var theme_name: ?[]const u8 = null;
    var own: Theme = .{};
    var section: []const u8 = "";
    var line_no: usize = 0;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw| {
        line_no += 1;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            const end = std.mem.indexOfScalar(u8, line, ']') orelse continue;
            section = std.mem.trim(u8, line[1..end], " \t");
            continue;
        }
        var key: []const u8 = undefined;
        var rest: []const u8 = undefined;
        if (line[0] == '"') {
            const q = quoted(line) orelse {
                cfg.note(line_no, "unreadable key", .{});
                continue;
            };
            key = q.text;
            rest = q.rest;
        } else {
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            key = std.mem.trim(u8, line[0..eq], " \t");
            rest = line[eq..];
        }
        rest = std.mem.trim(u8, rest, " \t");
        if (rest.len == 0 or rest[0] != '=') {
            cfg.note(line_no, "expected `key = value`", .{});
            continue;
        }
        const value = parseValue(rest[1..]) orelse {
            cfg.note(line_no, "unreadable value for {s}", .{key});
            continue;
        };
        const eql = std.mem.eql;
        const ok = blk: {
            if (eql(u8, section, "keys")) {
                if (value != .string) break :blk false;
                cfg.keys.append(gpa, .{ .key = key, .action = value.string }) catch {};
            } else if (eql(u8, section, "font")) {
                // The terminal's font is written in foot.ini (the earlier
                // teleportty reads this section of the same file).
                break :blk true;
            } else if (eql(u8, section, "ui.font")) {
                if (eql(u8, key, "family") and value == .string) cfg.ui_font_family = value.string else if (eql(u8, key, "size") and value == .number and value.number >= 10 and value.number <= 24) cfg.ui_font_size = @floatCast(value.number) else break :blk false;
            } else if (eql(u8, section, "terminal")) {
                if (!eql(u8, key, "command")) break :blk true;
                switch (value) {
                    .string => |s| {
                        var it = std.mem.tokenizeAny(u8, s, " \t");
                        while (it.next()) |tok| cfg.command.append(gpa, tok) catch {};
                    },
                    .list => |l| cfg.command.appendSlice(gpa, l) catch {},
                    else => break :blk false,
                }
            } else if (eql(u8, section, "theme")) {
                if (eql(u8, key, "name") and value == .string) theme_name = value.string else if (eql(u8, key, "inactive_opacity") and value == .number) cfg.inactive_opacity = @floatCast(std.math.clamp(value.number, 0.5, 1.0)) else if (eql(u8, key, "blur") and value == .boolean) cfg.blur = value.boolean else if (eql(u8, key, "opacity")) {
                    // (of the earlier teleportty; here it is alpha in foot.ini)
                } else if (value == .string) {
                    const c = parseHex(value.string) orelse break :blk false;
                    if (eql(u8, key, "background")) own.background = c else if (eql(u8, key, "foreground")) own.foreground = c else if (eql(u8, key, "accent")) own.accent = c else if (eql(u8, key, "once")) own.once = c else break :blk false;
                } else break :blk false;
            } else if (eql(u8, section, "ui")) {
                if (eql(u8, key, "scale") and value == .number and value.number >= 0.5 and value.number <= 4) cfg.scale = @floatCast(value.number);
            } else if (eql(u8, section, "keyboard")) {
                if (value != .string) break :blk false;
                if (eql(u8, key, "layout")) cfg.xkb_layout = dupZ(value.string) else if (eql(u8, key, "variant")) cfg.xkb_variant = dupZ(value.string) else if (eql(u8, key, "options")) cfg.xkb_options = dupZ(value.string) else if (eql(u8, key, "model")) cfg.xkb_model = dupZ(value.string) else break :blk false;
            } else if (eql(u8, section, "ssh")) {
                if (value != .boolean) break :blk false;
                if (eql(u8, key, "reconnect")) cfg.ssh_reconnect = value.boolean else if (eql(u8, key, "keepalive")) cfg.ssh_keepalive = value.boolean else break :blk false;
            } else if (eql(u8, section, "attention")) {
                if (eql(u8, key, "program_status") and value == .boolean) cfg.program_status = value.boolean else if (eql(u8, key, "blink") and value == .boolean) cfg.blink = value.boolean else if (eql(u8, key, "callout") and value == .boolean) cfg.callout = value.boolean else break :blk false;
            } else if (eql(u8, section, "share")) {
                if (!eql(u8, key, "relays")) break :blk false;
                var urls: std.ArrayList([]const u8) = .empty;
                switch (value) {
                    .string => |str| {
                        var it = std.mem.tokenizeAny(u8, str, ", \t");
                        while (it.next()) |tok| urls.append(gpa, tok) catch {};
                    },
                    .list => |l| urls.appendSlice(gpa, l) catch {},
                    else => break :blk false,
                }
                // (a comma would end the address where the list is handed on)
                for (urls.items) |url| {
                    const host_part = if (std.mem.startsWith(u8, url, "wss://")) url[6..] else if (std.mem.startsWith(u8, url, "ws://")) url[5..] else break :blk false;
                    if (host_part.len == 0 or url.len > 200) break :blk false;
                    for (url) |ch| if (ch <= ' ' or ch == ',' or ch == '"' or ch == 0x7f) break :blk false;
                }
                cfg.relays = urls;
            } else if (eql(u8, section, "session")) {
                if (value != .string) break :blk false;
                for (value.string) |ch| if (ch < 0x20 or ch == 0x7f) break :blk false;
                const text_ = std.mem.trim(u8, value.string, " ");
                if (eql(u8, key, "attach")) {
                    if (std.mem.indexOf(u8, text_, "{name}") == null) break :blk false;
                    cfg.session_attach = text_;
                } else if (eql(u8, key, "kill")) cfg.session_kill = text_ else if (eql(u8, key, "list")) cfg.session_list = text_ else break :blk false;
            } else if (eql(u8, section, "update")) {
                if (eql(u8, key, "check") and value == .boolean) cfg.update_check = value.boolean else break :blk false;
            } else if (eql(u8, section, "start")) {
                if (!eql(u8, key, "windows") or value != .string) break :blk false;
                if (eql(u8, value.string, "list")) cfg.start_list = true else if (eql(u8, value.string, "restore")) cfg.start_list = false else break :blk false;
            } else if (eql(u8, section, "input")) {
                if (eql(u8, key, "fcitx5") and value == .boolean) cfg.fcitx5 = value.boolean else break :blk false;
            }
            // Other sections belong to the earlier teleportty (ssh, update, ...).
            break :blk true;
        };
        if (!ok) cfg.note(line_no, "[{s}] {s}: not usable, ignored", .{ section, key });
    }

    if (theme_name) |name| loadTheme(&cfg, name);
    if (own.background) |c| cfg.theme.background = c;
    if (own.foreground) |c| cfg.theme.foreground = c;
    if (own.accent) |c| cfg.theme.accent = c;
    if (own.once) |c| cfg.theme.once = c;
    return cfg;
}

/// A file in Ghostty's theme format: only its colour lines are read.
fn loadTheme(cfg: *Config, name: []const u8) void {
    const data = findTheme(name) orelse {
        std.debug.print("teleportty-wl: theme \"{s}\" not found\n", .{name});
        return;
    };
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const val = std.mem.trim(u8, line[eq + 1 ..], " \t");
        const eql = std.mem.eql;
        if (eql(u8, key, "palette")) {
            const eq2 = std.mem.indexOfScalar(u8, val, '=') orelse continue;
            const n = std.fmt.parseInt(usize, std.mem.trim(u8, val[0..eq2], " \t"), 10) catch continue;
            if (n < 16) cfg.theme.palette[n] = parseHex(std.mem.trim(u8, val[eq2 + 1 ..], " \t"));
        } else if (eql(u8, key, "background")) {
            cfg.theme.background = parseHex(val);
        } else if (eql(u8, key, "foreground")) {
            cfg.theme.foreground = parseHex(val);
        } else if (eql(u8, key, "cursor-color")) {
            cfg.theme.cursor = parseHex(val);
        } else if (eql(u8, key, "cursor-text")) {
            cfg.theme.cursor_text = parseHex(val);
        } else if (eql(u8, key, "selection-background")) {
            cfg.theme.selection_bg = parseHex(val);
        } else if (eql(u8, key, "selection-foreground")) {
            cfg.theme.selection_fg = parseHex(val);
        }
    }
}

fn findTheme(name: []const u8) ?[]u8 {
    if (name.len == 0 or std.mem.indexOf(u8, name, "..") != null) return null;
    if (name[0] == '/') return readFile(name);
    // An absolute path names the file itself.
    if (name[0] == '/') return readFile(name);
    if (std.mem.indexOfScalar(u8, name, '/') != null) return null;

    var buf: [1024]u8 = undefined;
    var home_buf: [512]u8 = undefined;
    if (configHome(&home_buf)) |home| {
        for ([_][]const u8{ "teleportty", "ghostty" }) |app| {
            const p = std.fmt.bufPrint(&buf, "{s}/{s}/themes/{s}", .{ home, app, name }) catch continue;
            if (readFile(p)) |d| return d;
        }
    }
    var dirs = std.mem.tokenizeScalar(u8, getenv("XDG_DATA_DIRS") orelse "/usr/local/share:/usr/share", ':');
    while (dirs.next()) |dir| {
        const p = std.fmt.bufPrint(&buf, "{s}/ghostty/themes/{s}", .{ dir, name }) catch continue;
        if (readFile(p)) |d| return d;
    }
    return null;
}

extern "c" fn opendir(name: [*:0]const u8) ?*anyopaque;
extern "c" fn readdir(dir: *anyopaque) ?*extern struct { ino: u64, off: i64, reclen: u16, kind: u8, name: [256]u8 };
extern "c" fn closedir(dir: *anyopaque) c_int;

/// `teleportty-wl --list-themes`: the names `[theme] name` can take, in the
/// order the directories are looked through; a name is printed once.
pub fn listThemes() void {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var names: std.ArrayList([]const u8) = .empty;
    var buf: [1024]u8 = undefined;
    var home_buf: [512]u8 = undefined;
    var dirs_list: std.ArrayList([]const u8) = .empty;
    if (configHome(&home_buf)) |home| {
        for ([_][]const u8{ "teleportty", "ghostty" }) |app| {
            dirs_list.append(gpa, std.fmt.allocPrint(gpa, "{s}/{s}/themes", .{ home, app }) catch continue) catch {};
        }
    }
    var dirs = std.mem.tokenizeScalar(u8, getenv("XDG_DATA_DIRS") orelse "/usr/local/share:/usr/share", ':');
    while (dirs.next()) |dir| dirs_list.append(gpa, std.fmt.allocPrint(gpa, "{s}/ghostty/themes", .{dir}) catch continue) catch {};
    for (dirs_list.items) |dir| {
        const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{dir}, 0) catch continue;
        const d = opendir(z.ptr) orelse continue;
        defer _ = closedir(d);
        while (readdir(d)) |e| {
            const name = std.mem.sliceTo(&e.name, 0);
            if (name.len == 0 or name[0] == '.' or seen.contains(name)) continue;
            const copy = gpa.dupe(u8, name) catch continue;
            seen.put(gpa, copy, {}) catch continue;
            names.append(gpa, copy) catch {};
        }
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.ascii.lessThanIgnoreCase(a, b);
        }
    }.lt);
    var out: std.ArrayList(u8) = .empty;
    for (names.items) |n| out.print(gpa, "{s}\n", .{n}) catch {};
    _ = std.c.write(1, out.items.ptr, out.items.len);
}
