//! The child process that talks to the relays for a shared workspace
//! (this same program run as `teleportty-wl sync UUID`, see relay.zig), and the
//! pipe to it.
//!
//! The child's life hangs on that pipe: it ends when its stdin closes, so it
//! cannot outlive this process, however this process ends. Nothing here waits
//! for the child: its lines are read when they arrive, and what is written to
//! it is small and dropped if it does not take it.

const std = @import("std");
const posix = std.posix;
const wl = @import("wayland").server.wl;

const gpa = std.heap.c_allocator;
const log = std.log.scoped(.sync);

extern "c" fn execvp(file: [*:0]const u8, argv: [*:null]const ?[*:0]const u8) c_int;

pub const Sync = struct {
    pid: std.c.pid_t,
    /// our end of the child's stdin / stdout
    to: c_int,
    from: c_int,
    source: *wl.EventSource,
    pending: std.ArrayList(u8) = .empty,

    ctx: *anyopaque,
    /// One line the child wrote (a JSON object).
    on_line: *const fn (ctx: *anyopaque, line: []const u8) void,
    /// The child is gone; this Sync is already freed.
    on_gone: *const fn (ctx: *anyopaque) void,

    pub fn start(
        loop: *wl.EventLoop,
        /// what the child is: "sync" (with the UUID) or "update" (check, apply)
        mode: [*:0]const u8,
        uuid: [*:0]const u8,
        ctx: *anyopaque,
        on_line: *const fn (ctx: *anyopaque, line: []const u8) void,
        on_gone: *const fn (ctx: *anyopaque) void,
    ) !*Sync {
        var down: [2]c_int = undefined; // we write [1], the child reads [0]
        var up: [2]c_int = undefined; // the child writes [1], we read [0]
        // Close-on-exec: nothing else started from here may hold these open,
        // or the child would not see its stdin close when we go.
        if (std.c.pipe2(&down, .{ .CLOEXEC = true }) != 0) return error.PipeFailed;
        errdefer {
            _ = std.c.close(down[0]);
            _ = std.c.close(down[1]);
        }
        if (std.c.pipe2(&up, .{ .CLOEXEC = true }) != 0) return error.PipeFailed;
        errdefer {
            _ = std.c.close(up[0]);
            _ = std.c.close(up[1]);
        }

        const self = try gpa.create(Sync);
        errdefer gpa.destroy(self);

        const pid = std.c.fork();
        if (pid < 0) return error.ForkFailed;
        if (pid == 0) {
            _ = std.c.dup2(down[0], 0);
            _ = std.c.dup2(up[1], 1);
            _ = posix.system.sigprocmask(posix.SIG.SETMASK, &posix.sigemptyset(), null);
            const dfl = posix.Sigaction{
                .handler = .{ .handler = posix.SIG.DFL },
                .mask = posix.sigemptyset(),
                .flags = 0,
            };
            posix.sigaction(posix.SIG.PIPE, &dfl, null);
            posix.sigaction(posix.SIG.CHLD, &dfl, null);
            // This very program, even if the file has been replaced since.
            const argv = [_:null]?[*:0]const u8{ "teleportty-wl", mode, uuid };
            _ = execvp("/proc/self/exe", &argv);
            std.c._exit(127);
        }
        _ = std.c.close(down[0]);
        _ = std.c.close(up[1]);
        // A child that does not read must not stop us.
        const flags = std.c.fcntl(down[1], std.c.F.GETFL);
        _ = std.c.fcntl(down[1], std.c.F.SETFL, flags | @as(c_int, @bitCast(std.c.O{ .NONBLOCK = true })));

        self.* = .{
            .pid = pid,
            .to = down[1],
            .from = up[0],
            .source = undefined,
            .ctx = ctx,
            .on_line = on_line,
            .on_gone = on_gone,
        };
        self.source = try loop.addFd(*Sync, up[0], .{ .readable = true }, readable, self);
        return self;
    }

    /// Let the child go: its stdin closes, it ends by itself.
    pub fn stop(self: *Sync) void {
        self.source.remove();
        _ = std.c.close(self.to);
        _ = std.c.close(self.from);
        self.pending.deinit(gpa);
        gpa.destroy(self);
    }

    fn readable(_: c_int, _: wl.EventMask, self: *Sync) c_int {
        var buf: [16 * 1024]u8 = undefined;
        const r = std.c.read(self.from, &buf, buf.len);
        if (r <= 0) {
            const ctx = self.ctx;
            const on_gone = self.on_gone;
            self.stop();
            on_gone(ctx);
            return 0;
        }
        self.pending.appendSlice(gpa, buf[0..@intCast(r)]) catch return 0;
        // A line may be a whole window; anything larger than this is not ours.
        if (self.pending.items.len > 1024 * 1024) self.pending.clearRetainingCapacity();
        while (std.mem.indexOfScalar(u8, self.pending.items, '\n')) |nl| {
            // (the callback may not stop this Sync: it only takes the line)
            self.on_line(self.ctx, self.pending.items[0..nl]);
            const rest = self.pending.items.len - nl - 1;
            std.mem.copyForwards(u8, self.pending.items[0..rest], self.pending.items[nl + 1 ..]);
            self.pending.shrinkRetainingCapacity(rest);
        }
        return 0;
    }

    /// Hand the child a document to publish under d-tag D.
    pub fn put(self: *Sync, d: []const u8, json: []const u8, at: u64) void {
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(gpa);
        line.appendSlice(gpa, "{\"put\":{\"d\":") catch return;
        quote(&line, d) catch return;
        line.appendSlice(gpa, ",\"json\":") catch return;
        quote(&line, json) catch return;
        var num: [48]u8 = undefined;
        line.appendSlice(gpa, std.fmt.bufPrint(&num, ",\"at\":{d}}}}}\n", .{at}) catch return) catch return;
        const w = std.c.write(self.to, line.items.ptr, line.items.len);
        if (w != @as(isize, @intCast(line.items.len))) log.err("the sync helper did not take {s}", .{d});
    }
};

/// TEXT as a JSON string.
pub fn quote(out: *std.ArrayList(u8), text: []const u8) !void {
    try out.append(gpa, '"');
    for (text) |c| switch (c) {
        '"' => try out.appendSlice(gpa, "\\\""),
        '\\' => try out.appendSlice(gpa, "\\\\"),
        '\n' => try out.appendSlice(gpa, "\\n"),
        '\r' => try out.appendSlice(gpa, "\\r"),
        '\t' => try out.appendSlice(gpa, "\\t"),
        0...8, 11, 12, 14...0x1f => {
            var buf: [8]u8 = undefined;
            try out.appendSlice(gpa, std.fmt.bufPrint(&buf, "\\u{x:0>4}", .{c}) catch unreachable);
        },
        else => try out.append(gpa, c),
    };
    try out.append(gpa, '"');
}
