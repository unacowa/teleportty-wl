//! Follow the display scale of the desktop this compositor runs on.
//!
//! wlroots' Wayland backend shows an output as a plain window whose buffer is
//! taken at scale 1, so on a scaled desktop everything inside would be drawn
//! small and stretched. Here the outer compositor is asked, over the backend's
//! own connection, which scale it prefers for the window (fractional-scale-v1),
//! and a viewport on the window's surface (viewporter) says how large the
//! bigger buffer is meant to appear.

const std = @import("std");
const wayland = @import("wayland");
const cwl = wayland.client.wl;
const wp = wayland.client.wp;
const xdg = wayland.client.xdg;
const ext = wayland.client.ext;

const gpa = std.heap.c_allocator;

pub const HostScale = struct {
    display: *cwl.Display,
    registry: *cwl.Registry,
    viewporter: ?*wp.Viewporter = null,
    manager: ?*wp.FractionalScaleManagerV1 = null,

    seat: ?*cwl.Seat = null,
    keyboard: ?*cwl.Keyboard = null,
    activation: ?*xdg.ActivationV1 = null,
    /// For asking the desktop to blur what is behind a window (blurBehind).
    compositor: ?*cwl.Compositor = null,
    effects: ?*ext.BackgroundEffectManagerV1 = null,
    /// surfaces that asked before the desktop had announced the two above
    blur_waiting: std.ArrayList(*anyopaque) = .empty,
    /// Requests for attention the desktop has not answered yet.
    asking: std.ArrayList(*Ask) = .empty,

    /// Called when the globals have arrived (surfaces can be attached now).
    on_ready: *const fn (ctx: *anyopaque) void,
    /// Called when the desktop gives the keyboard to one of our surfaces
    /// (SURFACE), or takes it away (null).
    on_focus: *const fn (ctx: *anyopaque, surface: ?*anyopaque) void,
    /// Called with the desktop's keymap (text of SIZE bytes behind FD, which
    /// the callee closes).
    on_keymap: *const fn (ctx: *anyopaque, fd: i32, size: u32) void,
    ctx: *anyopaque,

    pub fn create(
        remote: *anyopaque,
        ctx: *anyopaque,
        on_ready: *const fn (ctx: *anyopaque) void,
        on_focus: *const fn (ctx: *anyopaque, surface: ?*anyopaque) void,
        on_keymap: *const fn (ctx: *anyopaque, fd: i32, size: u32) void,
    ) !*HostScale {
        const display: *cwl.Display = @ptrCast(remote);
        const hs = try gpa.create(HostScale);
        errdefer gpa.destroy(hs);
        hs.* = .{
            .display = display,
            .registry = try display.getRegistry(),
            .on_ready = on_ready,
            .on_focus = on_focus,
            .on_keymap = on_keymap,
            .ctx = ctx,
        };
        hs.registry.setListener(*HostScale, registryListener, hs);
        _ = display.flush();
        return hs;
    }

    pub fn ready(hs: *const HostScale) bool {
        return hs.viewporter != null and hs.manager != null;
    }

    fn registryListener(registry: *cwl.Registry, event: cwl.Registry.Event, hs: *HostScale) void {
        switch (event) {
            .global => |g| {
                const was = hs.ready();
                if (std.mem.orderZ(u8, g.interface, wp.Viewporter.interface.name) == .eq) {
                    hs.viewporter = registry.bind(g.name, wp.Viewporter, 1) catch null;
                } else if (std.mem.orderZ(u8, g.interface, wp.FractionalScaleManagerV1.interface.name) == .eq) {
                    hs.manager = registry.bind(g.name, wp.FractionalScaleManagerV1, 1) catch null;
                }
                else if (std.mem.orderZ(u8, g.interface, ext.BackgroundEffectManagerV1.interface.name) == .eq and hs.effects == null) {
                    hs.effects = registry.bind(g.name, ext.BackgroundEffectManagerV1, 1) catch null;
                } else if (std.mem.orderZ(u8, g.interface, cwl.Compositor.interface.name) == .eq and hs.compositor == null) {
                    hs.compositor = registry.bind(g.name, cwl.Compositor, 1) catch null;
                } else if (std.mem.orderZ(u8, g.interface, xdg.ActivationV1.interface.name) == .eq and hs.activation == null) {
                    hs.activation = registry.bind(g.name, xdg.ActivationV1, 1) catch null;
                } else if (std.mem.orderZ(u8, g.interface, cwl.Seat.interface.name) == .eq and hs.seat == null) {
                    hs.seat = registry.bind(g.name, cwl.Seat, 1) catch null;
                    if (hs.seat) |seat| seat.setListener(*HostScale, seatListener, hs);
                    _ = hs.display.flush();
                }
                if (!was and hs.ready()) hs.on_ready(hs.ctx);
                if (hs.effects != null and hs.compositor != null and hs.blur_waiting.items.len > 0) {
                    for (hs.blur_waiting.items) |surface| _ = blurBehind(hs, surface);
                    hs.blur_waiting.clearRetainingCapacity();
                }
            },
            .global_remove => {},
        }
    }

    fn seatListener(seat: *cwl.Seat, event: cwl.Seat.Event, hs: *HostScale) void {
        switch (event) {
            .capabilities => |e| {
                if (!e.capabilities.keyboard) {
                    // The desktop lost its keyboard: the object is dead from
                    // now on, a new one is needed when a keyboard comes back.
                    if (hs.keyboard) |kb| kb.destroy();
                    hs.keyboard = null;
                    _ = hs.display.flush();
                } else if (hs.keyboard == null) {
                    hs.keyboard = seat.getKeyboard() catch null;
                    if (hs.keyboard) |kb| kb.setListener(*HostScale, keyboardListener, hs);
                    _ = hs.display.flush();
                }
            },
            else => {},
        }
    }

    /// Only "which of our windows has the keyboard" is taken from here; the
    /// keys themselves come through wlroots' own keyboard on this connection.
    fn keyboardListener(_: *cwl.Keyboard, event: cwl.Keyboard.Event, hs: *HostScale) void {
        switch (event) {
            .keymap => |e| {
                if (e.format == .xkb_v1) hs.on_keymap(hs.ctx, e.fd, e.size) else _ = std.c.close(e.fd);
            },
            .enter => |e| if (e.surface) |surface| hs.on_focus(hs.ctx, surface),
            .leave => hs.on_focus(hs.ctx, null),
            else => {},
        }
    }
};

/// Ask the desktop to blur what is behind the whole of SURFACE
/// (ext-background-effect-v1). A desktop that does not announce the protocol
/// cannot be asked: nothing happens there. One that announces it but cannot
/// blur right now keeps the request and blurs when it can. If the desktop has
/// not listed its globals yet, the request is sent when it has. The effect
/// object lives as long as the surface's connection.
pub fn blurBehind(hs: *HostScale, surface_ptr: *anyopaque) bool {
    if (hs.effects == null or hs.compositor == null) {
        hs.blur_waiting.append(gpa, surface_ptr) catch {};
        return false;
    }
    const effects = hs.effects.?;
    const compositor = hs.compositor.?;
    const surface: *cwl.Surface = @ptrCast(surface_ptr);
    const effect = effects.getBackgroundEffect(surface) catch return false;
    const region = compositor.createRegion() catch return false;
    defer region.destroy();
    region.add(0, 0, std.math.maxInt(i32), std.math.maxInt(i32));
    effect.setBlurRegion(region);
    _ = hs.display.flush();
    return true;
}

/// One "this window wants attention" on its way to the desktop: the desktop
/// first hands out a token, the token then names the window.
const Ask = struct {
    hs: *HostScale,
    surface: *cwl.Surface,
    token: *xdg.ActivationTokenV1,

    fn listener(_: *xdg.ActivationTokenV1, event: xdg.ActivationTokenV1.Event, ask: *Ask) void {
        switch (event) {
            .done => |e| {
                const hs = ask.hs;
                if (hs.activation) |a| a.activate(e.token, ask.surface);
                ask.finish();
                _ = hs.display.flush();
            },
        }
    }

    fn finish(ask: *Ask) void {
        const hs = ask.hs;
        if (std.mem.indexOfScalar(*Ask, hs.asking.items, ask)) |i| _ = hs.asking.swapRemove(i);
        ask.token.destroy();
        gpa.destroy(ask);
    }
};

/// Ask the desktop to draw attention to the window behind SURFACE (a taskbar
/// highlight, usually). Without a key press to show for it, the desktop will
/// not raise the window, which is what is wanted here.
pub fn attention(hs: *HostScale, surface_ptr: *anyopaque) void {
    const activation = hs.activation orelse return;
    const surface: *cwl.Surface = @ptrCast(surface_ptr);
    for (hs.asking.items) |a| if (a.surface == surface) return;
    const ask = gpa.create(Ask) catch return;
    const token = activation.getActivationToken() catch {
        gpa.destroy(ask);
        return;
    };
    ask.* = .{ .hs = hs, .surface = surface, .token = token };
    hs.asking.append(gpa, ask) catch {
        token.destroy();
        gpa.destroy(ask);
        return;
    };
    token.setListener(*Ask, Ask.listener, ask);
    token.commit();
    _ = hs.display.flush();
}

/// SURFACE is about to go: nothing may name it any more.
pub fn forget(hs: *HostScale, surface_ptr: *anyopaque) void {
    const surface: *cwl.Surface = @ptrCast(surface_ptr);
    var i: usize = hs.asking.items.len;
    while (i > 0) {
        i -= 1;
        if (hs.asking.items[i].surface == surface) hs.asking.items[i].finish();
    }
    _ = hs.display.flush();
}

/// The outer side of one window.
pub const Surface = struct {
    hs: *HostScale,
    viewport: *wp.Viewport,
    fractional: *wp.FractionalScaleV1,
    /// Preferred scale, in 120ths; 0 until the outer compositor has said.
    scale120: u32 = 0,

    on_scale: *const fn (ctx: *anyopaque, scale: f32) void,
    ctx: *anyopaque,

    pub fn create(
        hs: *HostScale,
        surface: *cwl.Surface,
        ctx: *anyopaque,
        on_scale: *const fn (ctx: *anyopaque, scale: f32) void,
    ) !*Surface {
        const s = try gpa.create(Surface);
        errdefer gpa.destroy(s);
        const viewport = try hs.viewporter.?.getViewport(surface);
        errdefer viewport.destroy();
        s.* = .{
            .hs = hs,
            .viewport = viewport,
            .fractional = try hs.manager.?.getFractionalScale(surface),
            .on_scale = on_scale,
            .ctx = ctx,
        };
        s.fractional.setListener(*Surface, listener, s);
        _ = hs.display.flush();
        return s;
    }

    pub fn destroy(s: *Surface) void {
        s.fractional.destroy();
        s.viewport.destroy();
        _ = s.hs.display.flush();
        gpa.destroy(s);
    }

    /// The size the window's buffer is shown at, in the desktop's units.
    /// Takes effect with the next frame the backend commits.
    pub fn setLogicalSize(s: *Surface, width: i32, height: i32) void {
        s.viewport.setDestination(width, height);
    }

    fn listener(_: *wp.FractionalScaleV1, event: wp.FractionalScaleV1.Event, s: *Surface) void {
        switch (event) {
            .preferred_scale => |e| {
                if (e.scale == s.scale120 or e.scale == 0) return;
                s.scale120 = e.scale;
                s.on_scale(s.ctx, @as(f32, @floatFromInt(e.scale)) / 120.0);
            },
        }
    }
};
