//! `teleportty-wl sync UUID`: the relay side of a shared workspace, run as a
//! child process of teleportty (see sync.zig). Everything that waits for the
//! outside world is here and nowhere else.
//!
//! It holds no state and writes no files: teleportty hands it documents to
//! publish and gets back what the relays hold.
//!
//!   in:   {"put": {"d": D, "json": TEXT, "at": UNIXTIME}}
//!   out:  {"event": "hello", "protocol": 1, "relays": N}
//!         {"event": "found", "d": D, "json": TEXT, "at": UNIXTIME}   a copy a relay holds
//!         {"event": "ready", "count": N}                             the first fetch is over
//!         {"event": "published", "d": D, "ok": N, "of": M}
//!         {"event": "log", "text": TEXT}
//!
//! It ends when its stdin closes, which is when teleportty goes, however it
//! goes.
//!
//! What is shared is kept as NIP-78 addressable events (kind 30078), one per
//! d-tag, encrypted to a key made from the workspace UUID. The cryptography
//! is nostr/ (Rust, linked in); the WebSockets are libcurl's. One thread, one
//! loop. Relays: TELEPORTTY_RELAYS (comma separated) or the built-in list.

const std = @import("std");
const posix = std.posix;
const quote = @import("sync.zig").quote;

const gpa = std.heap.c_allocator;

const d_prefix = "teleportty/v2/";
const default_relays = [_][]const u8{
    "wss://relay.damus.io",
    "wss://nos.lol",
    "wss://relay.primal.net",
    "wss://nostr.mom",
    "wss://relay.snort.social",
    "wss://offchain.pub",
    "wss://relay.nostr.net",
};

/// How long the relays get to tell what they hold, before we go on without.
const fetch_ms = 8_000;
/// How long a relay gets to say whether it took an event.
const publish_ms = 5_000;
const ping_ms = 30_000;
/// A relay that has been silent this long, pings included, is gone.
const silent_ms = 90_000;
const max_message = 1024 * 1024;

// ---------------------------------------------------------------- nostr/ (Rust)

const Keys = opaque {};
extern fn tn_keys(uuid: [*:0]const u8) ?*Keys;
extern fn tn_pubkey(keys: *const Keys) ?[*:0]u8;
extern fn tn_seal(keys: *const Keys, d: [*:0]const u8, json: [*:0]const u8, at: u64) ?[*:0]u8;
extern fn tn_open(keys: *const Keys, event: [*:0]const u8, d: [*]u8, d_cap: usize, at: *u64) ?[*:0]u8;
extern fn tn_free(s: ?[*:0]u8) void;

// ---------------------------------------------------------------- libcurl

const Curl = opaque {};
const Multi = opaque {};
const Frame = extern struct { age: c_int, flags: c_int, offset: i64, bytesleft: i64, len: usize };
const Msg = extern struct { msg: c_int, easy: *Curl, data: extern union { whatever: ?*anyopaque, result: c_int } };
const WaitFd = extern struct { fd: c_int, events: c_short, revents: c_short };

// Loaded when the child starts, not linked: the compositor itself never
// has libcurl (and the TLS library behind it) in its address space.
var curl_global_init: *const fn (flags: c_long) callconv(.c) c_int = undefined;
var curl_easy_init: *const fn () callconv(.c) ?*Curl = undefined;
var curl_easy_cleanup: *const fn (easy: *Curl) callconv(.c) void = undefined;
var curl_easy_setopt: *const fn (easy: *Curl, option: c_int, ...) callconv(.c) c_int = undefined;
var curl_easy_getinfo: *const fn (easy: *Curl, info: c_int, ...) callconv(.c) c_int = undefined;
var curl_easy_strerror: *const fn (code: c_int) callconv(.c) [*:0]const u8 = undefined;
var curl_multi_init: *const fn () callconv(.c) ?*Multi = undefined;
var curl_multi_add_handle: *const fn (multi: *Multi, easy: *Curl) callconv(.c) c_int = undefined;
var curl_multi_remove_handle: *const fn (multi: *Multi, easy: *Curl) callconv(.c) c_int = undefined;
var curl_multi_perform: *const fn (multi: *Multi, running: *c_int) callconv(.c) c_int = undefined;
var curl_multi_poll: *const fn (multi: *Multi, extra: [*]WaitFd, n: c_uint, timeout_ms: c_int, numfds: ?*c_int) callconv(.c) c_int = undefined;
var curl_multi_info_read: *const fn (multi: *Multi, left: *c_int) callconv(.c) ?*Msg = undefined;
var curl_ws_recv: *const fn (easy: *Curl, buf: [*]u8, len: usize, got: *usize, meta: *?*const Frame) callconv(.c) c_int = undefined;
var curl_ws_send: *const fn (easy: *Curl, buf: [*]const u8, len: usize, sent: *usize, fragsize: i64, flags: c_uint) callconv(.c) c_int = undefined;

extern "c" fn dlopen(path: [*:0]const u8, mode: c_int) ?*anyopaque;
extern "c" fn dlsym(handle: *anyopaque, name: [*:0]const u8) ?*anyopaque;

fn loadCurl() bool {
    const lib = dlopen("libcurl.so.4", 2) orelse return false; // RTLD_NOW
    inline for (.{ "curl_global_init", "curl_easy_init", "curl_easy_cleanup", "curl_easy_setopt", "curl_easy_getinfo", "curl_easy_strerror", "curl_multi_init", "curl_multi_add_handle", "curl_multi_remove_handle", "curl_multi_perform", "curl_multi_poll", "curl_multi_info_read", "curl_ws_recv", "curl_ws_send" }) |name| {
        @field(@This(), name) = @ptrCast(@alignCast(dlsym(lib, name) orelse return false));
    }
    return true;
}

extern "c" fn prctl(option: c_int, ...) c_int;

const opt_url = 10002;
const opt_useragent = 10018;
const opt_nosignal = 99;
const opt_connect_only = 141;
const opt_connecttimeout_ms = 156;
const info_activesocket = 0x500000 + 44;
const msg_done = 1;
const e_again = 81;
const ws_text = 1 << 0;
const ws_binary = 1 << 1;
const ws_cont = 1 << 2;
const ws_close = 1 << 3;
const ws_ping = 1 << 4;
const wait_in = 1;
const wait_out = 4;

// ---------------------------------------------------------------- state

const Relay = struct {
    url: [:0]u8,
    easy: ?*Curl = null,
    state: enum { waiting, connecting, open } = .waiting,
    fd: c_int = -1,
    /// (waiting) when to try again
    retry_at: i64 = 0,
    fails: u32 = 0,
    /// It has answered, or failed, at least once since we started.
    tried: bool = false,
    eose: bool = false,
    opened_at: i64 = 0,
    last_rx: i64 = 0,
    last_ping: i64 = 0,
    /// the message being received
    in: std.ArrayList(u8) = .empty,
    /// whole messages still to send, and how much of the first one is sent
    out: std.ArrayList([]u8) = .empty,
    out_off: usize = 0,
};

/// An event sent, and the relays' answers to it so far.
const Pending = struct { id: [64]u8, d: []u8, ok: u32 = 0, answered: u32 = 0, of: u32, deadline: i64 };

var keys: *const Keys = undefined;
var multi: *Multi = undefined;
var relays: std.ArrayList(*Relay) = .empty;
/// The subscription, as it is sent to every relay.
var req: []u8 = &.{};
/// Per d-tag, the newest event we were given to publish, as the message to
/// send: a relay that comes (back) later gets it then.
var latest: std.StringHashMapUnmanaged([]u8) = .empty;
/// Per d-tag, the id of the event last passed on or sent: relays repeat.
var seen: std.StringHashMapUnmanaged([64]u8) = .empty;
var pending: std.ArrayList(Pending) = .empty;
var ready = false;
var started: i64 = 0;
var count: u64 = 0;

fn nowMs() i64 {
    var ts: posix.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

// ---------------------------------------------------------------- to teleportty

/// One line to teleportty. If it is gone, so are we.
fn say(line: []const u8) void {
    var off: usize = 0;
    while (off < line.len) {
        const w = std.c.write(1, line.ptr + off, line.len - off);
        if (w <= 0) std.process.exit(0);
        off += @intCast(w);
    }
}

fn log(comptime fmt: []const u8, args: anytype) void {
    const text = std.fmt.allocPrint(gpa, fmt, args) catch return;
    defer gpa.free(text);
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(gpa);
    line.appendSlice(gpa, "{\"event\":\"log\",\"text\":") catch return;
    quote(&line, text) catch return;
    line.appendSlice(gpa, "}\n") catch return;
    say(line.items);
}

fn sayFound(d: []const u8, json: []const u8, at: u64) void {
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(gpa);
    line.appendSlice(gpa, "{\"event\":\"found\",\"d\":") catch return;
    quote(&line, d) catch return;
    line.appendSlice(gpa, ",\"json\":") catch return;
    quote(&line, json) catch return;
    line.print(gpa, ",\"at\":{d}}}\n", .{at}) catch return;
    say(line.items);
}

fn sayPublished(p: *const Pending) void {
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(gpa);
    line.appendSlice(gpa, "{\"event\":\"published\",\"d\":") catch return;
    quote(&line, p.d) catch return;
    line.print(gpa, ",\"ok\":{d},\"of\":{d}}}\n", .{ p.ok, p.of }) catch return;
    say(line.items);
}

// ---------------------------------------------------------------- relays

fn connect(relay: *Relay) void {
    const easy = curl_easy_init() orelse return drop(relay, "out of memory");
    relay.easy = easy;
    _ = curl_easy_setopt(easy, opt_url, relay.url.ptr);
    _ = curl_easy_setopt(easy, opt_useragent, @as([*:0]const u8, "teleportty"));
    _ = curl_easy_setopt(easy, opt_nosignal, @as(c_long, 1));
    _ = curl_easy_setopt(easy, opt_connecttimeout_ms, @as(c_long, 10_000));
    // The WebSocket handshake, then the connection is ours to talk on.
    _ = curl_easy_setopt(easy, opt_connect_only, @as(c_long, 2));
    if (curl_multi_add_handle(multi, easy) != 0) return drop(relay, "could not start");
    relay.state = .connecting;
}

fn opened(relay: *Relay) void {
    var fd: c_int = -1;
    _ = curl_easy_getinfo(relay.easy.?, info_activesocket, &fd);
    if (fd < 0) return drop(relay, "no socket");
    const now = nowMs();
    relay.fd = fd;
    relay.state = .open;
    relay.eose = false;
    relay.opened_at = now;
    relay.last_rx = now;
    relay.last_ping = now;
    queue(relay, req);
    var it = latest.valueIterator();
    while (it.next()) |frame| queue(relay, frame.*);
}

/// The connection to RELAY is over (or never was); try again later.
fn drop(relay: *Relay, reason: []const u8) void {
    const now = nowMs();
    if (relay.easy) |easy| {
        _ = curl_multi_remove_handle(multi, easy);
        curl_easy_cleanup(easy);
    }
    relay.easy = null;
    relay.fd = -1;
    for (relay.out.items) |m| gpa.free(m);
    relay.out.clearRetainingCapacity();
    relay.out_off = 0;
    relay.in.clearRetainingCapacity();
    // One that held for a while starts over; one that keeps failing is
    // tried less and less often.
    if (relay.state == .open and now - relay.opened_at > 60_000) relay.fails = 0;
    relay.state = .waiting;
    relay.tried = true;
    relay.fails += 1;
    const wait: i64 = @min(60, @as(i64, 1) << @intCast(@min(relay.fails, 6)));
    relay.retry_at = now + wait * 1000;
    if (relay.fails == 1) log("{s}: {s}", .{ relay.url, reason });
}

fn queue(relay: *Relay, message: []const u8) void {
    const copy = gpa.dupe(u8, message) catch return;
    relay.out.append(gpa, copy) catch gpa.free(copy);
}

fn flush(relay: *Relay) void {
    const easy = relay.easy orelse return;
    while (relay.state == .open and relay.out.items.len > 0) {
        const m = relay.out.items[0];
        var sent: usize = 0;
        const rc = curl_ws_send(easy, m.ptr + relay.out_off, m.len - relay.out_off, &sent, 0, ws_text);
        relay.out_off += sent;
        if (rc == e_again) return;
        if (rc != 0) return drop(relay, std.mem.span(curl_easy_strerror(rc)));
        if (relay.out_off < m.len) {
            if (sent == 0) return;
            continue;
        }
        gpa.free(m);
        _ = relay.out.orderedRemove(0);
        relay.out_off = 0;
    }
}

fn receive(relay: *Relay) void {
    var buf: [16 * 1024]u8 = undefined;
    while (relay.state == .open) {
        const easy = relay.easy orelse return;
        var got: usize = 0;
        var meta: ?*const Frame = null;
        const rc = curl_ws_recv(easy, &buf, buf.len, &got, &meta);
        if (rc == e_again) return;
        if (rc != 0) return drop(relay, std.mem.span(curl_easy_strerror(rc)));
        const frame = meta orelse return drop(relay, "no frame");
        relay.last_rx = nowMs();
        if (frame.flags & ws_close != 0) return drop(relay, "closed by the relay");
        if (frame.flags & (ws_text | ws_binary) == 0) continue; // ping, pong
        relay.in.appendSlice(gpa, buf[0..got]) catch return drop(relay, "out of memory");
        if (relay.in.items.len > max_message) return drop(relay, "a message too large to be ours");
        if (frame.bytesleft > 0 or frame.flags & ws_cont != 0) continue;
        incoming(relay, relay.in.items);
        relay.in.clearRetainingCapacity();
    }
}

fn idOf(v: ?std.json.Value) ?[64]u8 {
    const x = v orelse return null;
    if (x != .string or x.string.len != 64) return null;
    return x.string[0..64].*;
}

/// One message of the relay.
fn incoming(relay: *Relay, text: []const u8) void {
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, text, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .array) return;
    const a = parsed.value.array.items;
    if (a.len < 2 or a[0] != .string) return;
    const kind = a[0].string;
    if (std.mem.eql(u8, kind, "EVENT")) {
        if (a.len < 3 or a[2] != .object) return;
        const id = idOf(a[2].object.get("id")) orelse return;
        const event = std.json.Stringify.valueAlloc(gpa, a[2], .{}) catch return;
        defer gpa.free(event);
        const event_z = gpa.dupeSentinel(u8, event, 0) catch return;
        defer gpa.free(event_z);
        var d_buf: [160]u8 = undefined;
        var at: u64 = 0;
        // (checks that it is ours: our key, a good signature)
        const json = tn_open(keys, event_z, &d_buf, d_buf.len, &at) orelse return;
        defer tn_free(json);
        const d = std.mem.sliceTo(&d_buf, 0);
        if (!std.mem.startsWith(u8, d, d_prefix)) return;
        if (!note(d, id)) return;
        count += 1;
        sayFound(d, std.mem.span(json), at);
    } else if (std.mem.eql(u8, kind, "EOSE")) {
        relay.eose = true;
        relay.tried = true;
    } else if (std.mem.eql(u8, kind, "OK")) {
        const id = idOf(a[1]) orelse return;
        const ok = a.len >= 3 and a[2] == .bool and a[2].bool;
        for (pending.items) |*p| {
            if (!std.mem.eql(u8, &p.id, &id)) continue;
            p.answered += 1;
            if (ok) p.ok += 1;
        }
    } else if (std.mem.eql(u8, kind, "CLOSED")) {
        // It will not tell us of changes any more.
        const why = if (a.len >= 3 and a[2] == .string) a[2].string else "subscription closed";
        drop(relay, why);
    }
}

/// Remember ID as the event last seen for D. False if it already was.
fn note(d: []const u8, id: [64]u8) bool {
    if (seen.getPtr(d)) |p| {
        if (std.mem.eql(u8, p, &id)) return false;
        p.* = id;
        return true;
    }
    const key = gpa.dupe(u8, d) catch return true;
    seen.put(gpa, key, id) catch gpa.free(key);
    return true;
}

// ---------------------------------------------------------------- from teleportty

fn command(text: []const u8) void {
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, text, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const p = parsed.value.object.get("put") orelse return;
    if (p != .object) return;
    const dv = p.object.get("d") orelse return;
    const jv = p.object.get("json") orelse return;
    if (dv != .string or jv != .string) return log("put: d and json are needed", .{});
    put(dv.string, jv.string, if (p.object.get("at")) |v| (if (v == .integer and v.integer > 0) @intCast(v.integer) else 0) else 0);
}

fn put(d: []const u8, json: []const u8, at: u64) void {
    if (!std.mem.startsWith(u8, d, d_prefix) or !(std.json.validate(gpa, json) catch false)) {
        return log("put {s}: refused", .{d});
    }
    const d_z = gpa.dupeSentinel(u8, d, 0) catch return;
    defer gpa.free(d_z);
    const json_z = gpa.dupeSentinel(u8, json, 0) catch return;
    defer gpa.free(json_z);
    const event = tn_seal(keys, d_z, json_z, at) orelse return log("put {s}: could not be sealed", .{d});
    defer tn_free(event);
    const event_text = std.mem.span(event);

    var id: [64]u8 = undefined;
    {
        const parsed = std.json.parseFromSlice(std.json.Value, gpa, event_text, .{}) catch return;
        defer parsed.deinit();
        if (parsed.value != .object) return;
        id = idOf(parsed.value.object.get("id")) orelse return;
    }
    _ = note(d, id);

    const frame = std.fmt.allocPrint(gpa, "[\"EVENT\",{s}]", .{event_text}) catch return;
    if (latest.getPtr(d)) |old| {
        gpa.free(old.*);
        old.* = frame;
    } else {
        const key = gpa.dupe(u8, d) catch return gpa.free(frame);
        latest.put(gpa, key, frame) catch {
            gpa.free(key);
            return gpa.free(frame);
        };
    }

    var of: u32 = 0;
    for (relays.items) |relay| {
        if (relay.state != .open) continue;
        queue(relay, frame);
        flush(relay);
        of += 1;
    }
    var p: Pending = .{ .id = id, .d = gpa.dupe(u8, d) catch return, .of = of, .deadline = nowMs() + publish_ms };
    if (of == 0) {
        // No relay right now. It is sent when one comes.
        p.of = @intCast(relays.items.len);
        sayPublished(&p);
        return gpa.free(p.d);
    }
    pending.append(gpa, p) catch gpa.free(p.d);
}

// ---------------------------------------------------------------- the loop

pub fn main(uuid: [*:0]const u8) noreturn {
    // If teleportty is killed: stdin closes, and for good measure a signal.
    _ = prctl(1, @as(c_ulong, 15)); // PR_SET_PDEATHSIG, SIGTERM
    _ = prctl(15, @as([*:0]const u8, "teleportty-sync")); // PR_SET_NAME: tell it apart in ps
    const ign = posix.Sigaction{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(posix.SIG.PIPE, &ign, null);

    keys = tn_keys(uuid) orelse {
        std.debug.print("teleportty-wl sync: not a UUID\n", .{});
        std.process.exit(2);
    };
    if (!loadCurl()) {
        log("libcurl (with WebSocket support, 8.11 or later) is needed for sharing", .{});
        // (not at once again and again: teleportty restarts us with a pause)
        std.process.exit(1);
    }
    _ = curl_global_init(3);
    multi = curl_multi_init() orelse std.process.exit(1);

    const pubkey = tn_pubkey(keys) orelse std.process.exit(1);
    req = std.fmt.allocPrint(gpa, "[\"REQ\",\"tp\",{{\"kinds\":[30078],\"authors\":[\"{s}\"]}}]", .{std.mem.span(pubkey)}) catch std.process.exit(1);
    tn_free(pubkey);

    const from_env: ?[]const u8 = if (std.c.getenv("TELEPORTTY_RELAYS")) |p| std.mem.span(p) else null;
    if (from_env != null and std.mem.trim(u8, from_env.?, " ,").len > 0) {
        var it = std.mem.tokenizeAny(u8, from_env.?, ", ");
        while (it.next()) |url| addRelay(url);
    } else for (default_relays) |url| addRelay(url);

    started = nowMs();
    {
        var hello: [64]u8 = undefined;
        say(std.fmt.bufPrint(&hello, "{{\"event\":\"hello\",\"protocol\":1,\"relays\":{d}}}\n", .{relays.items.len}) catch unreachable);
    }

    var input: std.ArrayList(u8) = .empty;
    var fds: std.ArrayList(WaitFd) = .empty;
    while (true) {
        var now = nowMs();
        for (relays.items) |relay| {
            if (relay.state == .waiting and now >= relay.retry_at) connect(relay);
        }
        var running: c_int = 0;
        _ = curl_multi_perform(multi, &running);
        var left: c_int = 0;
        while (curl_multi_info_read(multi, &left)) |m| {
            if (m.msg != msg_done) continue;
            const easy = m.easy;
            const result = m.data.result;
            for (relays.items) |relay| {
                if (relay.easy != easy or relay.state != .connecting) continue;
                if (result == 0) opened(relay) else drop(relay, std.mem.span(curl_easy_strerror(result)));
                break;
            }
        }

        now = nowMs();
        for (relays.items) |relay| {
            if (relay.state != .open) continue;
            receive(relay);
            flush(relay);
            if (relay.state != .open) continue;
            if (now - relay.last_rx > silent_ms) {
                drop(relay, "silent");
            } else if (now - relay.last_ping >= ping_ms and relay.out.items.len == 0) {
                var sent: usize = 0;
                _ = curl_ws_send(relay.easy.?, "", 0, &sent, 0, ws_ping);
                relay.last_ping = now;
            }
        }

        if (!ready) {
            // Every relay has told what it holds, or cannot be reached.
            var all = true;
            var any = false;
            for (relays.items) |relay| {
                if (relay.state == .open and relay.eose) any = true else if (!(relay.tried and relay.state != .open)) all = false;
            }
            if ((all and any) or now - started >= fetch_ms) {
                ready = true;
                var text: [64]u8 = undefined;
                say(std.fmt.bufPrint(&text, "{{\"event\":\"ready\",\"count\":{d}}}\n", .{count}) catch unreachable);
            }
        }

        var i: usize = pending.items.len;
        while (i > 0) {
            i -= 1;
            const p = &pending.items[i];
            if (p.answered < p.of and now < p.deadline) continue;
            sayPublished(p);
            gpa.free(p.d);
            _ = pending.swapRemove(i);
        }

        // Sleep until something comes, or the next thing is due.
        var due: i64 = now + 60_000;
        if (!ready) due = @min(due, started + fetch_ms);
        for (pending.items) |p| due = @min(due, p.deadline);
        fds.clearRetainingCapacity();
        fds.append(gpa, .{ .fd = 0, .events = wait_in, .revents = 0 }) catch std.process.exit(1);
        for (relays.items) |relay| switch (relay.state) {
            .waiting => due = @min(due, relay.retry_at),
            .connecting => {},
            .open => {
                due = @min(due, relay.last_ping + ping_ms);
                const events: c_short = if (relay.out.items.len > 0) wait_in | wait_out else wait_in;
                fds.append(gpa, .{ .fd = relay.fd, .events = events, .revents = 0 }) catch {};
            },
        };
        const timeout: c_int = @intCast(std.math.clamp(due - nowMs(), 0, 60_000));
        _ = curl_multi_poll(multi, fds.items.ptr, @intCast(fds.items.len), timeout, null);

        if (fds.items[0].revents != 0) {
            var buf: [16 * 1024]u8 = undefined;
            const r = std.c.read(0, &buf, buf.len);
            // teleportty closed our stdin, or is gone
            if (r <= 0) std.process.exit(0);
            input.appendSlice(gpa, buf[0..@intCast(r)]) catch std.process.exit(1);
            while (std.mem.indexOfScalar(u8, input.items, '\n')) |nl| {
                command(input.items[0..nl]);
                const rest = input.items.len - nl - 1;
                std.mem.copyForwards(u8, input.items[0..rest], input.items[nl + 1 ..]);
                input.shrinkRetainingCapacity(rest);
            }
            if (input.items.len > 4 * max_message) input.clearRetainingCapacity();
        }
    }
}

fn addRelay(url: []const u8) void {
    if (!std.mem.startsWith(u8, url, "wss://") and !std.mem.startsWith(u8, url, "ws://")) return;
    const relay = gpa.create(Relay) catch return;
    relay.* = .{ .url = gpa.dupeSentinel(u8, url, 0) catch return gpa.destroy(relay) };
    relays.append(gpa, relay) catch {};
}
