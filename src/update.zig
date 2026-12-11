//! `teleportty-wl update check|apply`: looking for a newer release and
//! putting it in place, as a child process of its own (the compositor only
//! reads its one line of answer; see the rules of the boundaries in docs/design.md).
//!
//! A release carries `latest.json` (version, where the executable is, its
//! SHA-256) and `latest.json.sig`, an Ed25519 signature of exactly those
//! bytes by the release key. The public half of that key is below. So one
//! signature says which version it is and which file it is: nothing is
//! taken from a release that the key did not sign, and a file that is not
//! the one named does not get in.
//!
//!   check  ->  "current" | "available VERSION" | "error WHY"
//!   apply  ->  "installed VERSION" | "current" | "error WHY"
//!
//! `check-dev` and `apply-dev` do the same for the development builds: the
//! newest build of main, kept in the release named `dev` (a prerelease,
//! which "latest" never is) as `dev.json` and `dev.json.sig`. Its version
//! is "X.Y.Z-dev.N". Such a version is no release's: what looks for
//! releases refuses it, so a development build cannot be handed out as one.
//!
//! The downloads are done by curl(1). TELEPORTTY_UPDATE_URL and
//! TELEPORTTY_UPDATE_KEY (both, for tests) name another place and key.

const std = @import("std");

const gpa = std.heap.c_allocator;

const repo = "unacowa/teleportty-wl";
const latest_url = "https://github.com/" ++ repo ++ "/releases/latest/download/";
const dev_url = "https://github.com/" ++ repo ++ "/releases/download/dev/";
const download_prefix = "https://github.com/" ++ repo ++ "/releases/download/";
/// The release key (Ed25519, the 32 bytes of the public key in base64).
pub const public_key = "qTbdDNOJX6m9zvjIFWFJ7a77gXN+ATWwltGmH3uk7yo=";

extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;
extern "c" fn waitpid(pid: std.c.pid_t, status: ?*c_int, options: c_int) std.c.pid_t;
extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;
extern "c" fn chmod(path: [*:0]const u8, mode: c_uint) c_int;

fn say(comptime fmt: []const u8, args: anytype) void {
    var buf: [400]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, fmt ++ "\n", args) catch return;
    _ = std.c.write(1, line.ptr, line.len);
}

fn fail(comptime fmt: []const u8, args: anytype) noreturn {
    say("error " ++ fmt, args);
    std.process.exit(1);
}

/// Run curl for URL. Without TO: what it wrote, at most MAX bytes. With TO:
/// into that file (an empty slice then).
fn fetch(url: []const u8, to: ?[:0]const u8, max: usize, any_scheme: bool) ?[]u8 {
    const url_z = gpa.dupeSentinel(u8, url, 0) catch return null;
    defer gpa.free(url_z);
    var fds: [2]c_int = undefined;
    if (std.c.pipe2(&fds, .{ .CLOEXEC = true }) != 0) return null;
    const pid = std.c.fork();
    if (pid < 0) return null;
    if (pid == 0) {
        _ = std.c.dup2(fds[1], 1);
        const null_fd = std.c.open("/dev/null", .{ .ACCMODE = .RDWR });
        if (null_fd >= 0) {
            _ = std.c.dup2(null_fd, 0);
            _ = std.c.dup2(null_fd, 2);
        }
        var argv: [16:null]?[*:0]const u8 = @splat(null);
        var n: usize = 0;
        const base = [_][*:0]const u8{ "curl", "-fsSL", "--max-time", "120", "--max-filesize", "100000000" };
        for (base) |a| {
            argv[n] = a;
            n += 1;
        }
        if (!any_scheme) {
            for ([_][*:0]const u8{ "--proto", "=https", "--tlsv1.2" }) |a| {
                argv[n] = a;
                n += 1;
            }
        }
        if (to) |path| {
            argv[n] = "-o";
            argv[n + 1] = path.ptr;
            n += 2;
        }
        argv[n] = "--";
        argv[n + 1] = url_z.ptr;
        _ = execvp("curl", &argv);
        std.c._exit(127);
    }
    _ = std.c.close(fds[1]);
    var data: std.ArrayList(u8) = .empty;
    var buf: [8192]u8 = undefined;
    while (true) {
        const r = std.c.read(fds[0], &buf, buf.len);
        if (r <= 0) break;
        if (data.items.len + @as(usize, @intCast(r)) > max) continue; // (too much: thrown away below)
        data.appendSlice(gpa, buf[0..@intCast(r)]) catch {};
    }
    _ = std.c.close(fds[0]);
    var status: c_int = 0;
    _ = waitpid(pid, &status, 0);
    if (status != 0) {
        data.deinit(gpa);
        return null;
    }
    return data.toOwnedSlice(gpa) catch null;
}

/// "1.2.3" (what follows a "-" does not count) as three numbers.
fn parseVersion(text: []const u8) ?[3]u32 {
    const core = text[0 .. std.mem.indexOfScalar(u8, text, '-') orelse text.len];
    var out: [3]u32 = .{ 0, 0, 0 };
    var it = std.mem.splitScalar(u8, core, '.');
    var i: usize = 0;
    while (it.next()) |part| : (i += 1) {
        if (i >= 3) return null;
        out[i] = std.fmt.parseInt(u32, part, 10) catch return null;
    }
    return if (i == 3) out else null;
}

fn newer(a: [3]u32, b: [3]u32) bool {
    for (a, b) |x, y| {
        if (x != y) return x > y;
    }
    return false;
}

/// The N of "X.Y.Z-dev.N"; 0 for a release and for a build of one's own
/// ("X.Y.Z-dev"): with the same X.Y.Z, any published development build is
/// newer than those. Null: not a version.
fn devNumber(text: []const u8) ?u32 {
    const i = std.mem.indexOfScalar(u8, text, '-') orelse return 0;
    const tail = text[i..];
    if (std.mem.eql(u8, tail, "-dev")) return 0;
    if (!std.mem.startsWith(u8, tail, "-dev.")) return null;
    return std.fmt.parseInt(u32, tail[5..], 10) catch null;
}

fn verify(message: []const u8, sig_b64: []const u8, key_b64: []const u8) bool {
    const Ed = std.crypto.sign.Ed25519;
    const dec = std.base64.standard.Decoder;
    var key: [32]u8 = undefined;
    var sig: [64]u8 = undefined;
    const k = std.mem.trim(u8, key_b64, " \r\n");
    const s = std.mem.trim(u8, sig_b64, " \r\n");
    if ((dec.calcSizeForSlice(k) catch return false) != key.len) return false;
    if ((dec.calcSizeForSlice(s) catch return false) != sig.len) return false;
    dec.decode(&key, k) catch return false;
    dec.decode(&sig, s) catch return false;
    const pk = Ed.PublicKey.fromBytes(key) catch return false;
    Ed.Signature.fromBytes(sig).verify(message, pk) catch return false;
    return true;
}

fn sha256File(path: [:0]const u8, out: *[64]u8) bool {
    const fd = std.c.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return false;
    defer _ = std.c.close(fd);
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [65536]u8 = undefined;
    while (true) {
        const r = std.c.read(fd, &buf, buf.len);
        if (r < 0) return false;
        if (r == 0) break;
        h.update(buf[0..@intCast(r)]);
    }
    var digest: [32]u8 = undefined;
    h.final(&digest);
    _ = std.fmt.bufPrint(out, "{x}", .{&digest}) catch return false;
    return true;
}

pub fn main(what_arg: []const u8, flag: []const u8, own_version: []const u8) noreturn {
    // (`update apply --dev` by hand is `update apply-dev`)
    var dev = std.mem.eql(u8, flag, "--dev");
    var what = what_arg;
    if (std.mem.endsWith(u8, what, "-dev")) {
        dev = true;
        what = what[0 .. what.len - 4];
    }
    const apply = std.mem.eql(u8, what, "apply");
    if ((!apply and !std.mem.eql(u8, what, "check")) or (flag.len > 0 and !std.mem.eql(u8, flag, "--dev"))) {
        std.debug.print("usage: teleportty-wl update check|apply [--dev]\n", .{});
        std.process.exit(2);
    }
    const doc: []const u8 = if (dev) "dev.json" else "latest.json";
    var base: []const u8 = if (dev) dev_url else latest_url;
    var key: []const u8 = public_key;
    var testing = false;
    if (getenv("TELEPORTTY_UPDATE_URL")) |u| if (getenv("TELEPORTTY_UPDATE_KEY")) |k| {
        base = std.mem.span(u);
        key = std.mem.span(k);
        testing = true;
    };

    var url_buf: [600]u8 = undefined;
    const manifest = fetch(std.fmt.bufPrint(&url_buf, "{s}{s}", .{ base, doc }) catch fail("address", .{}), null, 65536, testing) orelse fail("no answer for {s}", .{doc});
    const sig = fetch(std.fmt.bufPrint(&url_buf, "{s}{s}.sig", .{ base, doc }) catch fail("address", .{}), null, 4096, testing) orelse fail("no answer for {s}.sig", .{doc});
    if (!verify(manifest, sig, key)) fail("{s} is not signed by the release key", .{doc});

    const parsed = std.json.parseFromSlice(std.json.Value, gpa, manifest, .{}) catch fail("{s} cannot be read", .{doc});
    if (parsed.value != .object) fail("{s} cannot be read", .{doc});
    const o = parsed.value.object;
    const get = struct {
        fn f(obj: std.json.ObjectMap, name: []const u8) []const u8 {
            const v = obj.get(name) orelse return "";
            return if (v == .string) v.string else "";
        }
    }.f;
    const version = get(o, "version");
    const url = get(o, "url");
    const sum = get(o, "sha256");
    const theirs = parseVersion(version) orelse fail("{s} names no version", .{doc});
    const ours = parseVersion(own_version) orelse fail("this program has no version", .{});
    var is_newer = newer(theirs, ours);
    if (dev) {
        // "X.Y.Z-dev.N" and nothing else; with our X.Y.Z, the higher N.
        const n = devNumber(version) orelse fail("{s} names no version", .{doc});
        if (n == 0) fail("{s} names no development build", .{doc});
        const own_n = devNumber(own_version) orelse 0;
        if (std.mem.eql(u32, &theirs, &ours)) is_newer = n > own_n;
    } else {
        for (version) |ch| {
            if (!std.ascii.isDigit(ch) and ch != '.') fail("{s} names no version", .{doc});
        }
    }
    if (!is_newer) {
        say("current", .{});
        std.process.exit(0);
    }
    if (!apply) {
        say("available {s}", .{version});
        std.process.exit(0);
    }

    if (sum.len != 64) fail("{s} names no file", .{doc});
    if (!testing and !std.mem.startsWith(u8, url, if (dev) dev_url else download_prefix)) fail("{s} names a file somewhere else", .{doc});

    var exe_buf: [600]u8 = undefined;
    const n = std.c.readlink("/proc/self/exe", &exe_buf, exe_buf.len);
    if (n <= 0) fail("where this program is installed is not known", .{});
    var exe: []const u8 = exe_buf[0..@intCast(n)];
    if (std.mem.endsWith(u8, exe, " (deleted)")) exe = exe[0 .. exe.len - 10];
    var exe_z_buf: [620]u8 = undefined;
    var tmp_buf: [640]u8 = undefined;
    const exe_z = std.fmt.bufPrintSentinel(&exe_z_buf, "{s}", .{exe}, 0) catch fail("path", .{});
    // Beside the installed file, then renamed over it: whatever happens on
    // the way, the installed file is whole.
    const tmp = std.fmt.bufPrintSentinel(&tmp_buf, "{s}.download", .{exe}, 0) catch fail("path", .{});
    _ = std.c.unlink(tmp);
    if (fetch(url, tmp, 0, testing) == null) {
        _ = std.c.unlink(tmp);
        fail("the download failed", .{});
    }
    var got: [64]u8 = undefined;
    if (!sha256File(tmp, &got) or !std.ascii.eqlIgnoreCase(&got, sum)) {
        _ = std.c.unlink(tmp);
        fail("what was downloaded is not the file the release names", .{});
    }
    if (chmod(tmp, 0o755) != 0 or std.c.rename(tmp, exe_z) != 0) {
        _ = std.c.unlink(tmp);
        fail("could not put it in place of {s}", .{exe});
    }
    say("installed {s}", .{version});
    std.process.exit(0);
}
