//! What a program writes to its terminal passes through here, so that the
//! reports it makes about itself (OSC 7501, OSC 9;4) can be read: foot does
//! not tell anybody about them.
//!
//! No process is added for it. The program a pane runs (`zmx attach`, or the
//! ssh to it) is started by foot as before, by way of `teleportty-wl pane`,
//! which hands the terminal foot gave it to the compositor, takes another one
//! from it, and becomes that program (`paneMain`). The compositor then holds
//! both ends in between and one thread of it carries the bytes across
//! (`run`).
//!
//! The thread is kept to this (see "Boundary rules" in docs/design.md):
//!   - it carries bytes and looks at them; it does not interpret a report,
//!     it only cuts it out and hands it to the main thread;
//!   - nothing in it grows: the buffers, the pairs and the queue to the main
//!     thread are of fixed size, and what does not fit is dropped (a report)
//!     or waits in the kernel (the terminal's data);
//!   - it shares with the main thread only what is in this file, behind one
//!     lock, and tells it of news through one eventfd.

const std = @import("std");

pub const max_pairs = 256;
const buf_size = 16 * 1024;
/// A report longer than this is not one of ours.
pub const report_max = 1024;
const queue_len = 64;

// ---------------------------------------------------------------- libc

const Lock = extern struct { bytes: [64]u8 align(16) = @splat(0) };
extern "c" fn pthread_mutex_lock(m: *Lock) c_int;
extern "c" fn pthread_mutex_unlock(m: *Lock) c_int;
extern "c" fn pthread_create(t: *usize, attr: ?*const anyopaque, f: *const fn (?*anyopaque) callconv(.c) ?*anyopaque, arg: ?*anyopaque) c_int;
extern "c" fn pthread_sigmask(how: c_int, set: *const [128]u8, old: ?*[128]u8) c_int;
extern "c" fn pthread_setname_np(t: usize, name: [*:0]const u8) c_int;
extern "c" fn eventfd(initial: c_uint, flags: c_int) c_int;
extern "c" fn openpty(master: *c_int, slave: *c_int, name: ?[*]u8, termp: ?*const anyopaque, winp: ?*const Winsize) c_int;
extern "c" fn ioctl(fd: c_int, req: c_ulong, ...) c_int;
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;
extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
/// (glibc's is larger than the kernel's: room to spare)
const Termios = extern struct { bytes: [256]u8 align(16) = @splat(0) };
extern "c" fn tcgetattr(fd: c_int, t: *Termios) c_int;
extern "c" fn tcsetattr(fd: c_int, how: c_int, t: *const Termios) c_int;
extern "c" fn cfmakeraw(t: *Termios) void;

const Winsize = extern struct { row: u16 = 0, col: u16 = 0, xpixel: u16 = 0, ypixel: u16 = 0 };
const TIOCGWINSZ = 0x5413;
const TIOCSWINSZ = 0x5414;
const TIOCSCTTY = 0x540E;
const TIOCNOTTY = 0x5422;
const EFD_CLOEXEC = 0o2000000;
const EFD_NONBLOCK = 0o4000;

fn errno() std.c.E {
    return @enumFromInt(std.c._errno().*);
}

fn again() bool {
    const e = errno();
    return e == .AGAIN or e == .INTR;
}

fn nonblock(fd: c_int) void {
    const flags = std.c.fcntl(fd, std.c.F.GETFL);
    _ = std.c.fcntl(fd, std.c.F.SETFL, flags | @as(c_int, @bitCast(std.c.O{ .NONBLOCK = true })));
}

fn cloexec(fd: c_int) void {
    _ = std.c.fcntl(fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
}

// ---------------------------------------------------------------- shared

pub const Kind = enum(u8) {
    /// A report: the text between `ESC ]` and its end.
    report,
    /// The terminal was reset (`ESC c`).
    reset,
    /// Something was typed (told once after `wantInput`).
    input,
    /// The pair is gone.
    closed,
};

pub const Event = struct {
    key: u32 = 0,
    kind: Kind = .closed,
    len: u16 = 0,
    data: [report_max]u8 = undefined,

    pub fn text(ev: *const Event) []const u8 {
        return ev.data[0..ev.len];
    }
};

/// One way through a pair: read when empty, then written out to the end.
const Way = struct {
    buf: [buf_size]u8 = undefined,
    start: usize = 0,
    len: usize = 0,
    /// The source has something (or has ended): to be read when empty.
    ready: bool = false,
};

const Scan = enum { ground, esc, report, report_esc };

const Pair = struct {
    live: bool = false,
    key: u32 = 0,
    /// The terminal foot made (its program's side of it).
    term: c_int = -1,
    /// The terminal the program runs in (our side of it).
    pty: c_int = -1,
    out: Way = .{},
    in: Way = .{},
    /// The program's side has ended: what is left goes out, then the pair.
    ending: bool = false,
    size: Winsize = .{},
    want_input: std.atomic.Value(bool) = .init(false),

    scan: Scan = .ground,
    report: [report_max]u8 = undefined,
    report_len: usize = 0,
    report_over: bool = false,
};

var lock: Lock = .{};
/// A pair's memory is taken when its place is first used, and used again
/// by the next pair in that place.
var pairs: [max_pairs]?*Pair = @splat(null);
var queue: [queue_len]Event = @splat(.{});
var queue_start: usize = 0;
var queue_count: usize = 0;
/// Reports that found the queue full (for the log).
pub var dropped: std.atomic.Value(u32) = .init(0);

/// Readable when `next` has something.
pub var notify_fd: c_int = -1;
var wake_fd: c_int = -1;
var started = false;

/// Until when (monotonic ms) the sizes are looked at; 0: not now.
var watch_until: std.atomic.Value(i64) = .init(0);

fn nowMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

fn poke(fd: c_int) void {
    const one: u64 = 1;
    _ = std.c.write(fd, @ptrCast(&one), 8);
}

fn drain(fd: c_int) void {
    var n: u64 = 0;
    _ = std.c.read(fd, @ptrCast(&n), 8);
}

// ---------------------------------------------------------------- main thread

/// Start the thread. False: there is no relay, panes run as without it.
pub fn start() bool {
    if (started) return true;
    notify_fd = eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
    wake_fd = eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
    if (notify_fd < 0 or wake_fd < 0) return false;
    var t: usize = 0;
    if (pthread_create(&t, null, run, null) != 0) return false;
    _ = pthread_setname_np(t, "tty-relay");
    started = true;
    return true;
}

/// TERM is the terminal foot made for the pane KEY. Returns the terminal its
/// program is to run in (the caller hands it over and closes it), or null.
/// TERM is ours from here on, also when this fails.
pub fn add(key: u32, term: c_int) ?c_int {
    if (!started) {
        _ = std.c.close(term);
        return null;
    }
    var size: Winsize = .{};
    _ = ioctl(term, TIOCGWINSZ, &size);
    var master: c_int = -1;
    var slave: c_int = -1;
    if (openpty(&master, &slave, null, null, &size) != 0) {
        _ = std.c.close(term);
        return null;
    }
    // Bytes go through foot's terminal as they are: the one the program
    // runs in is where lines are edited and keys become signals.
    var raw: Termios = .{};
    if (tcgetattr(term, &raw) == 0) {
        cfmakeraw(&raw);
        _ = tcsetattr(term, 0, &raw);
    }
    cloexec(term);
    cloexec(master);
    nonblock(term);
    nonblock(master);

    _ = pthread_mutex_lock(&lock);
    var slot: ?*Pair = null;
    for (&pairs) |*place| {
        if (place.*) |p| {
            if (p.live) continue;
            slot = p;
        } else {
            const p = std.heap.c_allocator.create(Pair) catch break;
            p.* = .{};
            place.* = p;
            slot = p;
        }
        break;
    }
    if (slot) |p| {
        p.key = key;
        p.term = term;
        p.pty = master;
        p.out = .{ .buf = undefined };
        p.in = .{ .buf = undefined };
        p.ending = false;
        p.size = size;
        p.want_input.store(false, .monotonic);
        p.scan = .ground;
        p.report_len = 0;
        p.report_over = false;
        p.live = true;
    }
    _ = pthread_mutex_unlock(&lock);
    if (slot == null) {
        _ = std.c.close(term);
        _ = std.c.close(master);
        _ = std.c.close(slave);
        return null;
    }
    poke(wake_fd);
    return slave;
}

/// The next piece of news, if there is one.
pub fn next(ev: *Event) bool {
    drain(notify_fd);
    _ = pthread_mutex_lock(&lock);
    defer _ = pthread_mutex_unlock(&lock);
    if (queue_count == 0) return false;
    ev.* = queue[queue_start];
    queue_start = (queue_start + 1) % queue_len;
    queue_count -= 1;
    if (queue_count > 0) poke(notify_fd);
    return true;
}

/// Tell once when something is typed into the pane KEY.
pub fn wantInput(key: u32) void {
    _ = pthread_mutex_lock(&lock);
    defer _ = pthread_mutex_unlock(&lock);
    for (pairs) |place| if (place) |p| {
        if (p.live and p.key == key) p.want_input.store(true, .monotonic);
    };
}

/// A terminal may have got another size (foot tells its own terminal a
/// little after it was resized, and tells nobody else): look for a while.
pub fn sizesMayChange() void {
    if (!started) return;
    const was = watch_until.swap(nowMs() + 600, .monotonic);
    if (was == 0) poke(wake_fd);
}

// ---------------------------------------------------------------- the thread

fn push(key: u32, kind: Kind, data: []const u8) void {
    _ = pthread_mutex_lock(&lock);
    if (queue_count < queue_len) {
        const ev = &queue[(queue_start + queue_count) % queue_len];
        ev.key = key;
        ev.kind = kind;
        ev.len = @intCast(@min(data.len, report_max));
        @memcpy(ev.data[0..ev.len], data[0..ev.len]);
        queue_count += 1;
    } else {
        _ = dropped.fetchAdd(1, .monotonic);
    }
    _ = pthread_mutex_unlock(&lock);
    poke(notify_fd);
}

/// The reports the main thread knows what to do with.
fn wanted(text: []const u8) bool {
    const sw = std.mem.startsWith;
    return sw(u8, text, "7501;") or sw(u8, text, "9;4;") or sw(u8, text, "133;A") or sw(u8, text, "9911;");
}

fn look(p: *Pair, data: []const u8) void {
    for (data) |b| switch (p.scan) {
        .ground => if (b == 0x1b) {
            p.scan = .esc;
        },
        .esc => switch (b) {
            ']' => {
                p.scan = .report;
                p.report_len = 0;
                p.report_over = false;
            },
            'c' => {
                p.scan = .ground;
                push(p.key, .reset, "");
            },
            0x1b => {},
            else => p.scan = .ground,
        },
        .report => switch (b) {
            0x07 => finish(p),
            0x1b => p.scan = .report_esc,
            else => if (p.report_len < report_max) {
                p.report[p.report_len] = b;
                p.report_len += 1;
            } else {
                p.report_over = true;
            },
        },
        .report_esc => if (b == '\\') {
            finish(p);
        } else if (b == ']') {
            // (it was cut off by the start of another)
            p.scan = .report;
            p.report_len = 0;
            p.report_over = false;
        } else {
            p.scan = .ground;
        },
    };
}

fn finish(p: *Pair) void {
    p.scan = .ground;
    const text = p.report[0..p.report_len];
    if (!p.report_over and wanted(text)) push(p.key, .report, text);
}

fn close(p: *Pair) void {
    _ = pthread_mutex_lock(&lock);
    _ = std.c.close(p.term);
    _ = std.c.close(p.pty);
    p.term = -1;
    p.pty = -1;
    p.live = false;
    const key = p.key;
    _ = pthread_mutex_unlock(&lock);
    push(key, .closed, "");
}

/// Write what the way holds. False: the far side is gone.
fn flush(way: *Way, fd: c_int) bool {
    while (way.len > 0) {
        const w = std.c.write(fd, way.buf[way.start..].ptr, way.len);
        if (w < 0) return again();
        way.start += @intCast(w);
        way.len -= @intCast(w);
    }
    way.start = 0;
    return true;
}

const Got = enum { some, none, ended };

fn fill(way: *Way, fd: c_int) Got {
    const r = std.c.read(fd, &way.buf, way.buf.len);
    if (r > 0) {
        way.start = 0;
        way.len = @intCast(r);
        return .some;
    }
    way.ready = false;
    if (r < 0 and again()) return .none;
    return .ended;
}

/// Do what can be done for the pair now. False: it is closed.
fn work(p: *Pair) bool {
    var turns: usize = 0;
    // (not for ever on one pair: the others wait, and so does a size)
    while (turns < 8) : (turns += 1) {
        var moved = false;
        // The program's output, to foot.
        if (p.out.len > 0) {
            const before = p.out.len;
            if (!flush(&p.out, p.term)) {
                close(p);
                return false;
            }
            moved = moved or p.out.len != before;
        }
        if (p.out.len == 0 and p.out.ready and !p.ending) switch (fill(&p.out, p.pty)) {
            .some => {
                look(p, p.out.buf[0..p.out.len]);
                moved = true;
            },
            .none => {},
            .ended => p.ending = true,
        };
        if (p.ending and p.out.len == 0) {
            close(p);
            return false;
        }
        // What is typed (and what foot answers), to the program.
        if (p.in.len > 0 and !p.ending) {
            const before = p.in.len;
            if (!flush(&p.in, p.pty)) p.ending = true;
            moved = moved or p.in.len != before;
        }
        if (p.in.len == 0 and p.in.ready) switch (fill(&p.in, p.term)) {
            .some => {
                moved = true;
                if (p.want_input.swap(false, .monotonic)) push(p.key, .input, "");
            },
            .none => {},
            .ended => {
                close(p);
                return false;
            },
        };
        if (!moved) break;
    }
    return true;
}

fn sizes(live: *const [max_pairs]?*Pair) void {
    for (live) |place| {
        const p = place orelse continue;
        if (p.term < 0) continue;
        var now: Winsize = .{};
        if (ioctl(p.term, TIOCGWINSZ, &now) != 0) continue;
        if (now.row == p.size.row and now.col == p.size.col and now.xpixel == p.size.xpixel and now.ypixel == p.size.ypixel) continue;
        p.size = now;
        // (the kernel tells the program: SIGWINCH)
        _ = ioctl(p.pty, TIOCSWINSZ, &now);
    }
}

fn run(_: ?*anyopaque) callconv(.c) ?*anyopaque {
    // Signals are the main thread's.
    const all: [128]u8 = @splat(0xff);
    _ = pthread_sigmask(0, &all, null);

    var fds: [1 + 2 * max_pairs]std.c.pollfd = undefined;
    var whose: [1 + 2 * max_pairs]u16 = undefined;
    while (true) {
        var n: usize = 1;
        fds[0] = .{ .fd = wake_fd, .events = std.c.POLL.IN, .revents = 0 };
        var busy = false;
        // (`live` is set by the main thread under the lock; a pair seen
        // live here stays so until this thread closes it)
        _ = pthread_mutex_lock(&lock);
        var live: [max_pairs]?*Pair = undefined;
        for (pairs, 0..) |place, i| live[i] = if (place) |p| (if (p.live) p else null) else null;
        _ = pthread_mutex_unlock(&lock);

        for (live, 0..) |place, i| {
            const p = place orelse continue;
            // A side is asked about only for what is wanted of it now:
            // one that has ended would otherwise be reported for ever.
            var term_ev: i16 = 0;
            var pty_ev: i16 = 0;
            if (p.out.len > 0) term_ev |= std.c.POLL.OUT;
            if (p.in.len == 0 and !p.in.ready) term_ev |= std.c.POLL.IN;
            if (p.in.len > 0 and !p.ending) pty_ev |= std.c.POLL.OUT;
            if (p.out.len == 0 and !p.out.ready and !p.ending) pty_ev |= std.c.POLL.IN;
            if ((p.out.len == 0 and p.out.ready) or (p.in.len == 0 and p.in.ready)) busy = true;
            if (term_ev != 0) {
                fds[n] = .{ .fd = p.term, .events = term_ev, .revents = 0 };
                whose[n] = @intCast(i * 2);
                n += 1;
            }
            if (pty_ev != 0) {
                fds[n] = .{ .fd = p.pty, .events = pty_ev, .revents = 0 };
                whose[n] = @intCast(i * 2 + 1);
                n += 1;
            }
        }

        const until = watch_until.load(.monotonic);
        const timeout: c_int = if (busy) 0 else if (until != 0) 40 else -1;
        const got = std.c.poll(&fds, @intCast(n), timeout);
        if (got < 0 and !again()) continue;
        if (fds[0].revents != 0) drain(wake_fd);

        const gone = std.c.POLL.HUP | std.c.POLL.ERR | std.c.POLL.NVAL;
        for (fds[1..n], whose[1..n]) |f, w| {
            if (f.revents == 0) continue;
            const p = live[w / 2] orelse continue;
            // An end shows when it is read or written.
            if (w % 2 == 0) {
                if (f.revents & (std.c.POLL.IN | gone) != 0) p.in.ready = true;
            } else {
                if (f.revents & (std.c.POLL.IN | gone) != 0) p.out.ready = true;
            }
        }
        for (live) |place| {
            if (place) |p| _ = work(p);
        }

        if (until != 0) {
            sizes(&live);
            if (nowMs() > until) _ = watch_until.cmpxchgStrong(until, 0, .monotonic, .monotonic);
        }
    }
}

// ---------------------------------------------------------------- `teleportty-wl pane`

const Fd = extern struct {
    /// (the header and one descriptor: CMSG_LEN(4); the struct is CMSG_SPACE(4))
    len: usize = 20,
    level: c_int = std.c.SOL.SOCKET,
    type: c_int = 1, // SCM_RIGHTS
    fd: c_int = -1,
    pad: c_int = -1,
};

/// Send TEXT over the socket, with FD (if not -1) beside it.
pub fn sendWithFd(sock: c_int, text: []const u8, fd: c_int) bool {
    var iov = [1]std.posix.iovec_const{.{ .base = text.ptr, .len = text.len }};
    var c: Fd = .{ .fd = fd };
    const msg: std.c.msghdr_const = .{
        .name = null,
        .namelen = 0,
        .iov = &iov,
        .iovlen = 1,
        .control = if (fd >= 0) @ptrCast(&c) else null,
        .controllen = if (fd >= 0) @sizeOf(Fd) else 0,
        .flags = 0,
    };
    return std.c.sendmsg(sock, &msg, std.c.MSG.NOSIGNAL) == @as(isize, @intCast(text.len));
}

/// Read from the socket into BUF; FD is set to what came beside it, or -1.
pub fn recvWithFd(sock: c_int, buf: []u8, fd: *c_int) isize {
    var iov = [1]std.posix.iovec{.{ .base = buf.ptr, .len = buf.len }};
    var c: Fd = .{};
    var msg: std.c.msghdr = .{
        .name = null,
        .namelen = 0,
        .iov = &iov,
        .iovlen = 1,
        .control = @ptrCast(&c),
        .controllen = @sizeOf(Fd),
        .flags = 0,
    };
    fd.* = -1;
    const r = std.c.recvmsg(sock, &msg, std.c.MSG.CMSG_CLOEXEC);
    if (r >= 0 and msg.controllen >= 20 and c.level == std.c.SOL.SOCKET and c.type == 1) {
        fd.* = c.fd;
        // (a second one is not expected: not kept)
        if (c.len >= 24 and c.pad >= 0) _ = std.c.close(c.pad);
    }
    return r;
}

/// `teleportty-wl pane KEY COMMAND...`, run by foot in a pane's terminal: give
/// that terminal to the teleportty at PATH, take the one it gives, and
/// become COMMAND in it. If that cannot be done, COMMAND runs where it is,
/// as it did before there was a relay.
pub fn paneMain(path: [:0]const u8, key: []const u8, command: [*:null]const ?[*:0]const u8) noreturn {
    // What runs in the pane is not a client of the teleportty it is shown
    // in: a window it opens belongs on the desktop, and a shell that outlives
    // this teleportty must not be left with the name of a display that is gone.
    if (std.c.getenv("TELEPORTTY_HOST_DISPLAY")) |outer| {
        _ = setenv("WAYLAND_DISPLAY", outer, 1);
    } else {
        _ = unsetenv("WAYLAND_DISPLAY");
    }
    swap: {
        // (0: no relay)
        if (std.mem.eql(u8, key, "0")) break :swap;
        const sock = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM | std.c.SOCK.CLOEXEC, 0);
        if (sock < 0) break :swap;
        defer _ = std.c.close(sock);
        var addr: std.c.sockaddr.un = .{ .family = std.c.AF.UNIX, .path = undefined };
        if (path.len >= addr.path.len) break :swap;
        @memset(&addr.path, 0);
        @memcpy(addr.path[0..path.len], path);
        if (std.c.connect(sock, @ptrCast(&addr), @sizeOf(std.c.sockaddr.un)) != 0) break :swap;
        const tv: std.c.timeval = .{ .sec = 3, .usec = 0 };
        _ = std.c.setsockopt(sock, std.c.SOL.SOCKET, std.c.SO.RCVTIMEO, &tv, @sizeOf(std.c.timeval));

        var line_buf: [64]u8 = undefined;
        const line = std.fmt.bufPrint(&line_buf, "pane-tty {s}\n", .{key}) catch break :swap;
        if (!sendWithFd(sock, line, 0)) break :swap;
        var reply: [64]u8 = undefined;
        var mine: c_int = -1;
        const r = recvWithFd(sock, &reply, &mine);
        if (r < 2 or mine < 0 or !std.mem.startsWith(u8, reply[0..@intCast(r)], "ok")) {
            if (mine >= 0) _ = std.c.close(mine);
            break :swap;
        }

        // Leave foot's terminal (as the leader of the session, which takes
        // a hang-up to say so) and make the other one this session's.
        const ign = std.posix.Sigaction{ .handler = .{ .handler = std.posix.SIG.IGN }, .mask = std.posix.sigemptyset(), .flags = 0 };
        const dfl = std.posix.Sigaction{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
        std.posix.sigaction(std.posix.SIG.HUP, &ign, null);
        _ = ioctl(0, TIOCNOTTY);
        _ = ioctl(mine, TIOCSCTTY, @as(c_int, 0));
        _ = std.c.dup2(mine, 0);
        _ = std.c.dup2(mine, 1);
        _ = std.c.dup2(mine, 2);
        if (mine > 2) _ = std.c.close(mine);
        std.posix.sigaction(std.posix.SIG.HUP, &dfl, null);
    }
    _ = execvp(command[0].?, command);
    std.c._exit(127);
}
