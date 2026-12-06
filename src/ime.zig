//! Input method support: this compositor sits between an input method
//! (input-method-v2: fcitx5, connected by its OpenWaylandConnection call) and
//! the terminals (text-input-v3: foot), and passes text and state between them.
//!
//! While the input method holds a keyboard grab, keys go to it instead of the
//! focused pane; what it does not use comes back through its virtual keyboard.

const std = @import("std");
const wl = @import("wayland").server.wl;
const wlr = @import("wlroots");
const text = @import("text.zig");

const gpa = std.heap.c_allocator;
const log = std.log.scoped(.ime);

pub const Origin = struct { x: i32, y: i32, max_w: i32, max_h: i32 };

/// A popup handed to the owner to show.
pub const Shown = struct {
    /// ARGB8888, premultiplied, TEX_W x TEX_H
    pixels: []const u32,
    tex_w: i32,
    tex_h: i32,
    /// size in layout units
    w: i32,
    h: i32,
    /// the text cursor, in the layout
    anchor: wlr.Box,
    /// changes when the pixels have changed
    serial: u32,
};

/// How the owner shows a popup itself, if it can.
pub const Outside = struct {
    ctx: *anyopaque,
    /// False: not possible (now); the popup is drawn inside then.
    show: *const fn (ctx: *anyopaque, shown: *const Shown) bool,
    hide: *const fn (ctx: *anyopaque) void,
};

pub const Ime = struct {
    seat: *wlr.Seat,
    /// Where input-method popups (the candidate list) are drawn: above all panes.
    overlay: *wlr.SceneTree,
    /// Layout position of the focused surface, and the window it must stay in.
    origin: Origin = .{ .x = 0, .y = 0, .max_w = 0, .max_h = 0 },
    /// Colour put under the body of a popup, so that a translucent one (the
    /// input method's theme decides) is not read against the terminal's text.
    /// The owner sets it after init.
    plate: text.Rgb = .{ .r = 0, .g = 0, .b = 0 },
    /// The owner sets it after init, or leaves it.
    outside: ?Outside = null,

    text_input_mgr: *wlr.TextInputManagerV3,
    input_method_mgr: *wlr.InputMethodManagerV2,
    new_text_input: wl.Listener(*wlr.TextInputV3) = .init(handleNewTextInput),
    new_input_method: wl.Listener(*wlr.InputMethodV2) = .init(handleNewInputMethod),

    text_inputs: std.ArrayList(*TextInput) = .empty,
    popups: std.ArrayList(*Popup) = .empty,
    focused: ?*wlr.Surface = null,

    input_method: ?*wlr.InputMethodV2 = null,
    im_commit: wl.Listener(void) = .init(handleImCommit),
    im_grab: wl.Listener(*wlr.InputMethodV2.KeyboardGrab) = .init(handleImGrab),
    im_popup: wl.Listener(*wlr.InputPopupSurfaceV2) = .init(handleImPopup),
    im_destroy: wl.Listener(void) = .init(handleImDestroy),
    grab_destroy: wl.Listener(void) = .init(handleGrabDestroy),

    pub fn init(ime: *Ime, wl_server: *wl.Server, seat: *wlr.Seat, overlay: *wlr.SceneTree) !void {
        ime.* = .{
            .seat = seat,
            .overlay = overlay,
            .text_input_mgr = try wlr.TextInputManagerV3.create(wl_server),
            .input_method_mgr = try wlr.InputMethodManagerV2.create(wl_server),
        };
        ime.text_input_mgr.events.new_text_input.add(&ime.new_text_input);
        ime.input_method_mgr.events.new_input_method.add(&ime.new_input_method);
    }

    pub fn deinit(ime: *Ime) void {
        ime.new_text_input.link.remove();
        ime.new_input_method.link.remove();
    }

    /// The text input the input method is talking to, if any.
    fn activeTextInput(ime: *Ime) ?*wlr.TextInputV3 {
        for (ime.text_inputs.items) |ti| {
            if (ti.wlr.focused_surface != null and ti.wlr.current_enabled) return ti.wlr;
        }
        return null;
    }

    /// Keyboard focus moved to SURFACE (or nowhere).
    pub fn focus(ime: *Ime, surface: ?*wlr.Surface, origin: Origin) void {
        ime.origin = origin;
        if (ime.focused == surface) {
            ime.placePopups();
            return;
        }
        ime.focused = surface;
        for (ime.text_inputs.items) |ti| {
            if (ti.wlr.focused_surface) |old| {
                if (old == surface) continue;
                if (ti.wlr.current_enabled) ime.deactivate();
                ti.wlr.sendLeave();
            }
        }
        ime.enterFocused();
    }

    /// Tell the text inputs of the focused client that they may be used.
    fn enterFocused(ime: *Ime) void {
        const surface = ime.focused orelse return;
        if (ime.input_method == null) return;
        const client = surface.resource.getClient();
        for (ime.text_inputs.items) |ti| {
            if (ti.wlr.focused_surface != null) continue;
            if (ti.wlr.resource.getClient() == client) ti.wlr.sendEnter(surface);
        }
    }

    fn deactivate(ime: *Ime) void {
        const im = ime.input_method orelse return;
        if (!im.active) return;
        im.sendDeactivate();
        im.sendDone();
    }

    fn sendState(ime: *Ime, ti: *wlr.TextInputV3) void {
        const im = ime.input_method orelse return;
        if (ti.active_features.surrounding_text) {
            if (ti.current.surrounding.text) |t| {
                im.sendSurroundingText(t, ti.current.surrounding.cursor, ti.current.surrounding.anchor);
            }
        }
        im.sendTextChangeCause(ti.current.text_change_cause);
        if (ti.active_features.content_type) {
            im.sendContentType(ti.current.content_type.hint, ti.current.content_type.purpose);
        }
        im.sendDone();
        ime.placePopups();
    }

    // -------------------------------------------------------- keyboard

    /// The grab that should get this keyboard's keys instead of the focused
    /// pane, or null. Keys the input method itself sends are never grabbed.
    pub fn grabFor(ime: *Ime, device: *wlr.InputDevice) ?*wlr.InputMethodV2.KeyboardGrab {
        const im = ime.input_method orelse return null;
        const grab = im.keyboard_grab orelse return null;
        if (device.getVirtualKeyboard()) |vkb| {
            if (vkb.resource.getClient() == im.resource.getClient()) return null;
        }
        return grab;
    }

    // -------------------------------------------------------- text inputs

    fn handleNewTextInput(listener: *wl.Listener(*wlr.TextInputV3), wlr_ti: *wlr.TextInputV3) void {
        const ime: *Ime = @fieldParentPtr("new_text_input", listener);
        const ti = gpa.create(TextInput) catch return;
        ti.* = .{ .ime = ime, .wlr = wlr_ti };
        ime.text_inputs.append(gpa, ti) catch {
            gpa.destroy(ti);
            return;
        };
        wlr_ti.events.enable.add(&ti.enable);
        wlr_ti.events.commit.add(&ti.commit);
        wlr_ti.events.disable.add(&ti.disable);
        wlr_ti.events.destroy.add(&ti.destroy);
        ime.enterFocused();
    }

    // -------------------------------------------------------- input method

    fn handleNewInputMethod(listener: *wl.Listener(*wlr.InputMethodV2), im: *wlr.InputMethodV2) void {
        const ime: *Ime = @fieldParentPtr("new_input_method", listener);
        if (ime.input_method != null) {
            log.info("a second input method connected; refusing it", .{});
            im.sendUnavailable();
            return;
        }
        ime.input_method = im;
        im.events.commit.add(&ime.im_commit);
        im.events.grab_keyboard.add(&ime.im_grab);
        im.events.new_popup_surface.add(&ime.im_popup);
        im.events.destroy.add(&ime.im_destroy);
        ime.enterFocused();
    }

    fn handleImCommit(listener: *wl.Listener(void)) void {
        const ime: *Ime = @fieldParentPtr("im_commit", listener);
        const im = ime.input_method orelse return;
        const ti = ime.activeTextInput() orelse return;

        if (im.current.preedit.text) |t| {
            ti.sendPreeditString(t, im.current.preedit.cursor_begin, im.current.preedit.cursor_end);
        }
        if (im.current.commit_text) |t| ti.sendCommitString(t);
        if (im.current.delete.before_length != 0 or im.current.delete.after_length != 0) {
            ti.sendDeleteSurroundingText(im.current.delete.before_length, im.current.delete.after_length);
        }
        ti.sendDone();
    }

    fn handleImGrab(listener: *wl.Listener(*wlr.InputMethodV2.KeyboardGrab), grab: *wlr.InputMethodV2.KeyboardGrab) void {
        const ime: *Ime = @fieldParentPtr("im_grab", listener);
        grab.setKeyboard(ime.seat.getKeyboard());
        grab.events.destroy.add(&ime.grab_destroy);
    }

    fn handleGrabDestroy(listener: *wl.Listener(void)) void {
        const ime: *Ime = @fieldParentPtr("grab_destroy", listener);
        ime.grab_destroy.link.remove();
        // The pane missed the modifier changes made during the grab.
        if (ime.seat.getKeyboard()) |kb| ime.seat.keyboardNotifyModifiers(&kb.modifiers);
    }

    fn handleImPopup(listener: *wl.Listener(*wlr.InputPopupSurfaceV2), wlr_popup: *wlr.InputPopupSurfaceV2) void {
        const ime: *Ime = @fieldParentPtr("im_popup", listener);
        const popup = gpa.create(Popup) catch return;
        const tree = ime.overlay.createSceneTree() catch {
            gpa.destroy(popup);
            return;
        };
        // (the plate first: it lies under the surface)
        const plate = tree.createSceneBuffer(null) catch null;
        _ = tree.createSceneSubsurfaceTree(wlr_popup.surface) catch {
            tree.node.destroy();
            gpa.destroy(popup);
            return;
        };
        popup.* = .{ .ime = ime, .wlr = wlr_popup, .tree = tree, .plate = plate };
        popup.drawPlate();
        ime.popups.append(gpa, popup) catch {};
        wlr_popup.events.destroy.add(&popup.destroy);
        wlr_popup.surface.events.commit.add(&popup.commit);
        ime.placePopups();
    }

    fn handleImDestroy(listener: *wl.Listener(void)) void {
        const ime: *Ime = @fieldParentPtr("im_destroy", listener);
        ime.im_commit.link.remove();
        ime.im_grab.link.remove();
        ime.im_popup.link.remove();
        ime.im_destroy.link.remove();
        ime.input_method = null;
        for (ime.text_inputs.items) |ti| {
            if (ti.wlr.focused_surface != null) ti.wlr.sendLeave();
        }
    }

    /// Put the candidate window under the text cursor. The owner is asked to
    /// show it (as a popup of the desktop, which then decides where exactly
    /// and may let it reach outside the window); if it cannot, the popup is
    /// drawn inside the window, above the cursor when there is no room below.
    pub fn placePopups(ime: *Ime) void {
        const ti = ime.activeTextInput();
        var out_used = false;
        defer if (!out_used) if (ime.outside) |o| o.hide(o.ctx);
        for (ime.popups.items) |popup| {
            popup.outside = false;
            const t = ti orelse {
                popup.tree.node.setEnabled(false);
                continue;
            };
            var rect: wlr.Box = if (t.active_features.cursor_rectangle)
                t.current.cursor_rectangle
            else
                .{ .x = 0, .y = 0, .width = 0, .height = 0 };
            const pw = popup.wlr.surface.current.width;
            const ph = popup.wlr.surface.current.height;
            var x = ime.origin.x + rect.x;
            var y = ime.origin.y + rect.y + rect.height;
            if (!out_used and pw > 0 and ph > 0) outside: {
                const o = ime.outside orelse break :outside;
                const c = popup.pixels orelse break :outside;
                if (!o.show(o.ctx, &.{
                    .pixels = c.data,
                    .tex_w = c.width,
                    .tex_h = c.height,
                    .w = pw,
                    .h = ph,
                    .anchor = .{ .x = x, .y = ime.origin.y + rect.y, .width = rect.width, .height = rect.height },
                    .serial = popup.serial,
                })) break :outside;
                out_used = true;
                popup.outside = true;
                popup.tree.node.setEnabled(false);
                // (as if it were right under the cursor)
                rect.x = 0;
                rect.y = -rect.height;
                popup.wlr.sendTextInputRectangle(&rect);
                continue;
            }
            popup.tree.node.setEnabled(true);
            if (x + pw > ime.origin.max_w) x = @max(0, ime.origin.max_w - pw);
            if (y + ph > ime.origin.max_h) y = @max(0, ime.origin.y + rect.y - ph);
            popup.tree.node.setPosition(x, y);
            // The input method wants the cursor relative to its popup.
            rect.x = ime.origin.x + rect.x - x;
            rect.y = ime.origin.y + rect.y - y;
            popup.wlr.sendTextInputRectangle(&rect);
        }
    }
};

const TextInput = struct {
    ime: *Ime,
    wlr: *wlr.TextInputV3,

    enable: wl.Listener(void) = .init(handleEnable),
    commit: wl.Listener(void) = .init(handleCommit),
    disable: wl.Listener(void) = .init(handleDisable),
    destroy: wl.Listener(void) = .init(handleDestroy),

    fn handleEnable(listener: *wl.Listener(void)) void {
        const ti: *TextInput = @fieldParentPtr("enable", listener);
        const im = ti.ime.input_method orelse return;
        im.sendActivate();
        ti.ime.sendState(ti.wlr);
    }

    fn handleCommit(listener: *wl.Listener(void)) void {
        const ti: *TextInput = @fieldParentPtr("commit", listener);
        if (ti.wlr.current_enabled) ti.ime.sendState(ti.wlr);
    }

    fn handleDisable(listener: *wl.Listener(void)) void {
        const ti: *TextInput = @fieldParentPtr("disable", listener);
        if (ti.wlr.focused_surface == null) return;
        ti.ime.deactivate();
        ti.ime.placePopups();
    }

    fn handleDestroy(listener: *wl.Listener(void)) void {
        const ti: *TextInput = @fieldParentPtr("destroy", listener);
        const ime = ti.ime;
        if (ti.wlr.focused_surface != null and ti.wlr.current_enabled) ime.deactivate();
        ti.enable.link.remove();
        ti.commit.link.remove();
        ti.disable.link.remove();
        ti.destroy.link.remove();
        if (std.mem.indexOfScalar(*TextInput, ime.text_inputs.items, ti)) |i| {
            _ = ime.text_inputs.swapRemove(i);
        }
        gpa.destroy(ti);
    }
};

const Popup = struct {
    ime: *Ime,
    wlr: *wlr.InputPopupSurfaceV2,
    /// holds the plate and, above it, the popup's surface
    tree: *wlr.SceneTree,
    plate: ?*wlr.SceneBuffer,
    /// The popup over its plate, for showing it outside the window.
    pixels: ?*text.Canvas = null,
    serial: u32 = 0,
    /// shown outside the window at the moment
    outside: bool = false,

    commit: wl.Listener(*wlr.Surface) = .init(handleCommit),
    destroy: wl.Listener(void) = .init(handleDestroy),

    fn handleCommit(listener: *wl.Listener(*wlr.Surface), _: *wlr.Surface) void {
        const popup: *Popup = @fieldParentPtr("commit", listener);
        popup.drawPlate();
        popup.ime.placePopups();
        // Shown outside, the surface is not in the scene, which would tell
        // the input method when its picture has been used.
        if (popup.outside) {
            var now: std.posix.timespec = undefined;
            _ = std.c.clock_gettime(.MONOTONIC, &now);
            popup.wlr.surface.sendFrameDone(&now);
        }
    }

    /// Make the plate in the shape of the popup's body: opaque where the
    /// popup is more than faintly there, nothing under its shadow and round
    /// corners. Needs the popup's pixels, which only a renderer that keeps
    /// them in memory hands out; with another one there is no plate.
    fn drawPlate(popup: *Popup) void {
        const plate = popup.plate orelse return;
        const surface = popup.wlr.surface;
        const texture = if (surface.buffer) |b| b.texture else null;
        const canvas = made: {
            const t = texture orelse break :made null;
            const c = text.Canvas.create(@intCast(t.width), @intCast(t.height)) catch break :made null;
            if (!t.readPixels(&.{
                .data = @ptrCast(c.data.ptr),
                .format = 0x34325241, // ARGB8888
                .stride = t.width * 4,
                .dst_x = 0,
                .dst_y = 0,
                .src_box = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
            })) {
                c.drop();
                break :made null;
            }
            break :made c;
        };
        if (popup.pixels) |old| old.drop();
        popup.pixels = null;
        popup.serial +%= 1;
        const c = canvas orelse {
            plate.setBuffer(null);
            return;
        };
        defer c.drop();
        const whole = if (popup.ime.outside != null) text.Canvas.create(c.width, c.height) catch null else null;
        const rgb = popup.ime.plate;
        for (c.data, 0..) |*px, i| {
            // from a quarter of full strength up, reaching opaque at a half
            // (a ramp instead of a step keeps round corners smooth)
            const src = px.*;
            const a: u32 = src >> 24;
            const k: u32 = @min(255, (a -| 64) * 4);
            px.* = k << 24 | (rgb.r * k / 255) << 16 | (rgb.g * k / 255) << 8 | (rgb.b * k / 255);
            if (whole) |w| {
                // the popup over the plate
                const rest = 255 - a;
                var out: u32 = 0;
                inline for (.{ 24, 16, 8, 0 }) |shift| {
                    const s: u32 = (src >> shift) & 0xff;
                    const p: u32 = (px.* >> shift) & 0xff;
                    out |= @as(u32, @min(255, s + p * rest / 255)) << shift;
                }
                w.data[i] = out;
            }
        }
        popup.pixels = whole;
        plate.setBuffer(&c.base);
        plate.setDestSize(surface.current.width, surface.current.height);
    }

    fn handleDestroy(listener: *wl.Listener(void)) void {
        const popup: *Popup = @fieldParentPtr("destroy", listener);
        const ime = popup.ime;
        popup.commit.link.remove();
        popup.destroy.link.remove();
        popup.tree.node.destroy();
        if (popup.pixels) |c| c.drop();
        if (std.mem.indexOfScalar(*Popup, ime.popups.items, popup)) |i| {
            _ = ime.popups.swapRemove(i);
        }
        gpa.destroy(popup);
        ime.placePopups();
    }
};
