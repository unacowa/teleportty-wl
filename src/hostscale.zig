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
    /// For a panel shown as a popup of the desktop (panelShow).
    wm_base: ?*xdg.WmBase = null,
    shm: ?*cwl.Shm = null,
    panel: ?*Panel = null,
    /// Requests for attention the desktop has not answered yet.
    asking: std.ArrayList(*Ask) = .empty,
    /// For asking the desktop to put a window back where it was (place).
    session_manager: ?*xdg.SessionManagerV1 = null,
    session: ?*xdg.SessionV1 = null,
    places: std.ArrayList(*Place) = .empty,
    /// Called with the name the desktop gave to a new session, to be kept.
    on_session: ?*const fn (ctx: *anyopaque, id: []const u8) void = null,

    /// Called when the globals have arrived (surfaces can be attached now).
    on_ready: *const fn (ctx: *anyopaque) void,
    /// Called when the desktop gives the keyboard to one of our surfaces
    /// (SURFACE), or takes it away (null).
    on_focus: *const fn (ctx: *anyopaque, surface: ?*anyopaque) void,
    /// Called with the desktop's keymap (text of SIZE bytes behind FD, which
    /// the callee closes).
    on_keymap: *const fn (ctx: *anyopaque, fd: i32, size: u32) void,
    /// Called with the desktop's key repeat: RATE keys a second (0: none)
    /// after DELAY milliseconds.
    on_repeat: *const fn (ctx: *anyopaque, rate: i32, delay: i32) void,
    ctx: *anyopaque,

    pub fn create(
        remote: *anyopaque,
        ctx: *anyopaque,
        on_ready: *const fn (ctx: *anyopaque) void,
        on_focus: *const fn (ctx: *anyopaque, surface: ?*anyopaque) void,
        on_keymap: *const fn (ctx: *anyopaque, fd: i32, size: u32) void,
        on_repeat: *const fn (ctx: *anyopaque, rate: i32, delay: i32) void,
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
            .on_repeat = on_repeat,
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
                } else if (std.mem.orderZ(u8, g.interface, xdg.WmBase.interface.name) == .eq and hs.wm_base == null) {
                    // (a binding of our own, next to the one wlroots holds)
                    hs.wm_base = registry.bind(g.name, xdg.WmBase, @min(g.version, 3)) catch null;
                    if (hs.wm_base) |wm| wm.setListener(*HostScale, wmBaseListener, hs);
                } else if (std.mem.orderZ(u8, g.interface, cwl.Shm.interface.name) == .eq and hs.shm == null) {
                    hs.shm = registry.bind(g.name, cwl.Shm, 1) catch null;
                } else if (std.mem.orderZ(u8, g.interface, xdg.SessionManagerV1.interface.name) == .eq and hs.session_manager == null) {
                    hs.session_manager = registry.bind(g.name, xdg.SessionManagerV1, 1) catch null;
                } else if (std.mem.orderZ(u8, g.interface, xdg.ActivationV1.interface.name) == .eq and hs.activation == null) {
                    hs.activation = registry.bind(g.name, xdg.ActivationV1, 1) catch null;
                } else if (std.mem.orderZ(u8, g.interface, cwl.Seat.interface.name) == .eq and hs.seat == null) {
                    // (4: the keyboard tells its repeat rate)
                    hs.seat = registry.bind(g.name, cwl.Seat, @min(g.version, 4)) catch null;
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

    fn wmBaseListener(wm: *xdg.WmBase, event: xdg.WmBase.Event, hs: *HostScale) void {
        switch (event) {
            .ping => |e| {
                wm.pong(e.serial);
                _ = hs.display.flush();
            },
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

    /// Only "which of our windows has the keyboard", the keymap and the
    /// repeat rate are taken from here; the
    /// keys themselves come through wlroots' own keyboard on this connection.
    fn keyboardListener(_: *cwl.Keyboard, event: cwl.Keyboard.Event, hs: *HostScale) void {
        switch (event) {
            .keymap => |e| {
                if (e.format == .xkb_v1) hs.on_keymap(hs.ctx, e.fd, e.size) else _ = std.c.close(e.fd);
            },
            .enter => |e| if (e.surface) |surface| hs.on_focus(hs.ctx, surface),
            .leave => hs.on_focus(hs.ctx, null),
            .repeat_info => |e| hs.on_repeat(hs.ctx, e.rate, e.delay),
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
    // (a popup must go before its parent does)
    panelHide(hs);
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

// ------------------------------------------------------------------ panel

extern fn wl_proxy_get_class(proxy: *anyopaque) [*:0]const u8;
extern fn memfd_create(name: [*:0]const u8, flags: c_uint) c_int;

/// The xdg_surface and the xdg_toplevel wlroots made for the window of OUTPUT
/// (a wlr_output of OUTPUT_SIZE bytes, whose wl_surface is SURFACE). wlroots
/// has no call that hands them out, so they are read from wlroots' own record
/// of the window: the layout of wlroots 0.20
/// (backend, link, surface, own_surface, frame_callback, xdg_surface,
/// xdg_toplevel, straight after the wlr_output). Every step is checked, and
/// null is the answer when anything is not as expected.
fn windowObjects(output: *anyopaque, output_size: usize, surface: *anyopaque) ?struct { *xdg.Surface, *xdg.Toplevel } {
    const at = std.mem.alignForward(usize, @intFromPtr(output) + output_size, @alignOf(usize));
    const words: [*]const usize = @ptrFromInt(at);
    if (words[3] != @intFromPtr(surface)) return null;
    if (words[4] & 0xff != 1) return null; // own_surface
    for ([_]usize{ words[6], words[7] }) |w| if (w == 0 or w % @alignOf(usize) != 0) return null;
    const xs: *anyopaque = @ptrFromInt(words[6]);
    const top: *anyopaque = @ptrFromInt(words[7]);
    if (std.mem.orderZ(u8, wl_proxy_get_class(xs), "xdg_surface") != .eq) return null;
    if (std.mem.orderZ(u8, wl_proxy_get_class(top), "xdg_toplevel") != .eq) return null;
    return .{ @ptrCast(xs), @ptrCast(top) };
}

/// The parent a popup of the window needs.
pub fn windowXdgSurface(output: *anyopaque, output_size: usize, surface: *anyopaque) ?*xdg.Surface {
    return (windowObjects(output, output_size, surface) orelse return null)[0];
}

// ------------------------------------------------------------------ place
//
// Where a window is on the desktop (its virtual desktop, its position) is
// the desktop's to know and to keep. With xdg-session-management a window is
// given a name before it first shows, and the desktop puts a window of a
// name it has seen back where that one was when it closed. The desktop
// writes a window's place down when the window closes, and only while the
// handle given here is still alive: so a handle outlives its window.

/// The desktop's handle for one named window.
pub const Place = struct {
    top: *xdg.ToplevelSessionV1,
    /// the window itself (wlroots' object), alive as long as the window
    toplevel: *xdg.Toplevel,
    /// No handle could be had again (placeRename): nothing to do any more.
    dead: bool = false,
    name_buf: [64]u8 = undefined,
    name_len: usize = 0,
    /// Its window closed: the handle goes at the next call here.
    gone: bool = false,

    fn name(p: *const Place) []const u8 {
        return p.name_buf[0..p.name_len];
    }
};

/// Open the session the windows are named in: the one called ID if the
/// desktop still knows it. ON_ID is told the name of a new one. To be called
/// once, after the desktop's globals have arrived.
pub fn sessionStart(hs: *HostScale, id: ?[*:0]const u8, on_id: *const fn (ctx: *anyopaque, id: []const u8) void) void {
    const manager = hs.session_manager orelse return;
    if (hs.session != null) return;
    hs.on_session = on_id;
    const session = manager.getSession(.launch, id) catch return;
    session.setListener(*HostScale, sessionListener, hs);
    hs.session = session;
    _ = hs.display.flush();
}

fn sessionListener(session: *xdg.SessionV1, event: xdg.SessionV1.Event, hs: *HostScale) void {
    switch (event) {
        .created => |e| if (hs.on_session) |f| f(hs.ctx, std.mem.span(e.session_id)),
        .restored => {},
        // Another program took the session: every handle is dead.
        .replaced => {
            for (hs.places.items) |p| {
                p.top.destroy();
                gpa.destroy(p);
            }
            hs.places.clearRetainingCapacity();
            session.destroy();
            hs.session = null;
        },
    }
}

fn placeSweep(hs: *HostScale) void {
    var i: usize = hs.places.items.len;
    while (i > 0) {
        i -= 1;
        const p = hs.places.items[i];
        if (!p.gone) continue;
        p.top.destroy();
        gpa.destroy(p);
        _ = hs.places.swapRemove(i);
    }
}

fn placeNamed(hs: *HostScale, name: []const u8) ?*Place {
    for (hs.places.items) |p| if (!p.gone and std.mem.eql(u8, p.name(), name)) return p;
    return null;
}

/// Name the window of OUTPUT (see windowObjects), which has not shown yet.
/// BACK: the desktop puts it where the window of that name last was;
/// otherwise it opens like any new window and only its name is noted. Null
/// when the desktop keeps no places, or the name is taken.
pub fn place(hs: *HostScale, output: *anyopaque, output_size: usize, surface: *anyopaque, name: []const u8, back: bool) ?*Place {
    const session = hs.session orelse return null;
    placeSweep(hs);
    if (name.len == 0 or name.len > 63 or placeNamed(hs, name) != null) return null;
    const top = (windowObjects(output, output_size, surface) orelse return null)[1];
    const p = gpa.create(Place) catch return null;
    var z: [64]u8 = @splat(0);
    @memcpy(z[0..name.len], name);
    const handle = if (back) session.restoreToplevel(top, @ptrCast(&z)) else blk: {
        session.removeToplevel(@ptrCast(&z));
        break :blk session.addToplevel(top, @ptrCast(&z));
    };
    p.* = .{ .toplevel = top, .top = handle catch {
        gpa.destroy(p);
        return null;
    } };
    @memcpy(p.name_buf[0..name.len], name);
    p.name_len = name.len;
    hs.places.append(gpa, p) catch {};
    return p;
}

/// The window is known by another name from now on: where it is now is
/// what counts, not where a window of that name was. (Not with the
/// protocol's rename: KWin 6.8 answers that with a fatal error when it
/// still holds a place under the new name.)
pub fn placeRename(hs: *HostScale, p: *Place, name: []const u8) void {
    const session = hs.session orelse return;
    placeSweep(hs);
    if (p.dead or name.len == 0 or name.len > 63 or std.mem.eql(u8, p.name(), name) or placeNamed(hs, name) != null) return;
    var old: [64]u8 = @splat(0);
    @memcpy(old[0..p.name_len], p.name());
    var z: [64]u8 = @splat(0);
    @memcpy(z[0..name.len], name);
    p.top.destroy();
    session.removeToplevel(@ptrCast(&old));
    session.removeToplevel(@ptrCast(&z));
    @memcpy(p.name_buf[0..name.len], name);
    p.name_len = name.len;
    if (session.addToplevel(p.toplevel, @ptrCast(&z))) |top| {
        p.top = top;
    } else |_| {
        // (no handle: the place of this window is not kept)
        for (hs.places.items, 0..) |q, i| if (q == p) {
            _ = hs.places.swapRemove(i);
            break;
        };
        p.dead = true;
    }
    _ = hs.display.flush();
}

/// The window of P is closing. FOR_GOOD: it will not come back, the desktop
/// need not keep its place.
pub fn placeDrop(hs: *HostScale, p: *Place, for_good: bool) void {
    placeSweep(hs);
    if (p.dead) return gpa.destroy(p);
    if (!for_good) {
        p.gone = true;
        return;
    }
    // Without its handle nothing is written down when the window closes.
    for (hs.places.items, 0..) |q, i| if (q == p) {
        _ = hs.places.swapRemove(i);
        break;
    };
    p.top.destroy();
    if (hs.session) |session| {
        var z: [64]u8 = @splat(0);
        @memcpy(z[0..p.name_len], p.name());
        session.removeToplevel(@ptrCast(&z));
    }
    gpa.destroy(p);
    _ = hs.display.flush();
}

/// No window of NAME will come back.
pub fn placeForget(hs: *HostScale, name: []const u8) void {
    const session = hs.session orelse return;
    if (name.len == 0 or name.len > 63 or placeNamed(hs, name) != null) return;
    var z: [64]u8 = @splat(0);
    @memcpy(z[0..name.len], name);
    session.removeToplevel(@ptrCast(&z));
    _ = hs.display.flush();
}

pub const PanelRequest = struct {
    /// ARGB8888, premultiplied, TEX_W x TEX_H
    pixels: []const u32,
    tex_w: i32,
    tex_h: i32,
    /// size in the desktop's units
    w: i32,
    h: i32,
    /// the rectangle to stay next to, in the parent window
    ax: i32,
    ay: i32,
    aw: i32,
    ah: i32,
    /// changes when the pixels have changed
    serial: u32,
};

/// A picture shown as a popup of one of our windows, placed by the desktop
/// under a rectangle of the window (above it when there is no room on the
/// screen). It may reach outside the window. It takes no keys and no clicks.
const Panel = struct {
    hs: *HostScale,
    parent: *xdg.Surface,
    surface: *cwl.Surface,
    viewport: *wp.Viewport,
    xdg_surface: *xdg.Surface,
    popup: *xdg.Popup,
    /// the desktop has said where the popup is: buffers may be attached
    configured: bool = false,
    /// the desktop closed it
    gone: bool = false,
    /// waits for the first configure
    next: ?*cwl.Buffer = null,
    /// all buffers alive (the desktop may still read a replaced one)
    buffers: std.ArrayList(*cwl.Buffer) = .empty,
    req: PanelRequest,
    token: u32 = 0,

    fn positioner(hs: *HostScale, req: *const PanelRequest) ?*xdg.Positioner {
        const pos = hs.wm_base.?.createPositioner() catch return null;
        pos.setSize(@max(req.w, 1), @max(req.h, 1));
        pos.setAnchorRect(req.ax, req.ay, @max(req.aw, 1), @max(req.ah, 1));
        pos.setAnchor(.bottom_left);
        pos.setGravity(.bottom_right);
        pos.setConstraintAdjustment(.{ .slide_x = true, .flip_y = true });
        return pos;
    }

    fn create(hs: *HostScale, parent: *xdg.Surface, req: *const PanelRequest) ?*Panel {
        const panel = gpa.create(Panel) catch return null;
        const surface = hs.compositor.?.createSurface() catch {
            gpa.destroy(panel);
            return null;
        };
        made: {
            const viewport = hs.viewporter.?.getViewport(surface) catch break :made;
            const xdg_surface = hs.wm_base.?.getXdgSurface(surface) catch break :made;
            const pos = positioner(hs, req) orelse break :made;
            defer pos.destroy();
            const popup = xdg_surface.getPopup(parent, pos) catch break :made;
            panel.* = .{
                .hs = hs,
                .parent = parent,
                .surface = surface,
                .viewport = viewport,
                .xdg_surface = xdg_surface,
                .popup = popup,
                .req = req.*,
            };
            // Clicks go through it, to whatever is under it: wlroots, which
            // reads the pointer on this connection, does not know the surface.
            if (hs.compositor.?.createRegion()) |empty| {
                surface.setInputRegion(empty);
                empty.destroy();
            } else |_| {}
            xdg_surface.setListener(*Panel, surfaceListener, panel);
            popup.setListener(*Panel, popupListener, panel);
            surface.commit();
            return panel;
        }
        surface.destroy();
        gpa.destroy(panel);
        return null;
    }

    fn destroy(panel: *Panel) void {
        panel.popup.destroy();
        panel.xdg_surface.destroy();
        panel.viewport.destroy();
        panel.surface.destroy();
        for (panel.buffers.items) |b| b.destroy();
        panel.buffers.deinit(gpa);
        gpa.destroy(panel);
    }

    /// Copy the pixels into memory the desktop can read.
    fn upload(panel: *Panel) void {
        const req = &panel.req;
        const size: usize = @intCast(req.tex_w * req.tex_h * 4);
        if (size == 0 or req.pixels.len * 4 < size) return;
        const fd = memfd_create("teleportty-panel", 1); // MFD_CLOEXEC
        if (fd < 0) return;
        defer _ = std.c.close(fd);
        if (std.c.ftruncate(fd, @intCast(size)) != 0) return;
        const map = std.c.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
        if (map == std.c.MAP_FAILED) return;
        @memcpy(@as([*]u8, @ptrCast(map))[0..size], std.mem.sliceAsBytes(req.pixels)[0..size]);
        _ = std.c.munmap(@alignCast(map), size);
        const pool = panel.hs.shm.?.createPool(fd, @intCast(size)) catch return;
        defer pool.destroy();
        const buffer = pool.createBuffer(0, req.tex_w, req.tex_h, req.tex_w * 4, .argb8888) catch return;
        panel.buffers.append(gpa, buffer) catch {
            buffer.destroy();
            return;
        };
        buffer.setListener(*Panel, bufferListener, panel);
        if (panel.configured) panel.attach(buffer) else panel.next = buffer;
    }

    fn attach(panel: *Panel, buffer: *cwl.Buffer) void {
        panel.surface.attach(buffer, 0, 0);
        panel.surface.damage(0, 0, std.math.maxInt(i32), std.math.maxInt(i32));
        panel.viewport.setDestination(@max(panel.req.w, 1), @max(panel.req.h, 1));
        panel.surface.commit();
    }

    fn surfaceListener(xdg_surface: *xdg.Surface, event: xdg.Surface.Event, panel: *Panel) void {
        switch (event) {
            .configure => |e| {
                xdg_surface.ackConfigure(e.serial);
                panel.configured = true;
                if (panel.next) |b| {
                    panel.next = null;
                    panel.attach(b);
                } else panel.surface.commit();
                _ = panel.hs.display.flush();
            },
        }
    }

    fn popupListener(_: *xdg.Popup, event: xdg.Popup.Event, panel: *Panel) void {
        switch (event) {
            .popup_done => panel.gone = true,
            else => {},
        }
    }

    /// The desktop does not read BUFFER any more.
    fn bufferListener(buffer: *cwl.Buffer, event: cwl.Buffer.Event, panel: *Panel) void {
        switch (event) {
            .release => {
                if (panel.next == buffer) return;
                const i = std.mem.indexOfScalar(*cwl.Buffer, panel.buffers.items, buffer) orelse return;
                // (the newest one is the one on show: it stays)
                if (i + 1 == panel.buffers.items.len) return;
                _ = panel.buffers.orderedRemove(i);
                buffer.destroy();
            },
        }
    }
};

/// Show REQ as a popup of the window behind PARENT, or bring the one on show
/// up to date. False when the desktop lacks what it takes; nothing is shown
/// then.
pub fn panelShow(hs: *HostScale, parent: *xdg.Surface, req: *const PanelRequest) bool {
    if (hs.wm_base == null or hs.shm == null or hs.compositor == null or hs.viewporter == null) return false;
    if (hs.panel) |p| if (p.gone or p.parent != parent) panelHide(hs);
    if (hs.panel) |p| {
        const old = p.req;
        p.req = req.*;
        if (old.ax != req.ax or old.ay != req.ay or old.aw != req.aw or old.ah != req.ah or old.w != req.w or old.h != req.h) {
            if (p.popup.getVersion() >= 3) {
                if (Panel.positioner(hs, req)) |pos| {
                    p.token +%= 1;
                    p.popup.reposition(pos, p.token);
                    pos.destroy();
                }
            } else {
                // an old desktop: a popup cannot move, a new one is made
                panelHide(hs);
                return panelShow(hs, parent, req);
            }
        }
        if (old.serial != req.serial or old.w != req.w or old.h != req.h) p.upload();
    } else {
        const p = Panel.create(hs, parent, req) orelse return false;
        hs.panel = p;
        p.upload();
    }
    _ = hs.display.flush();
    return true;
}

pub fn panelHide(hs: *HostScale) void {
    const p = hs.panel orelse return;
    hs.panel = null;
    p.destroy();
    _ = hs.display.flush();
}
