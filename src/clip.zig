//! Clipboard and primary selection shared with the desktop this compositor
//! runs on.
//!
//! The outer compositor is reached over the connection wlroots' Wayland
//! backend already holds, with ext-data-control-v1. Nothing is copied ahead of
//! time: each side only learns which types the other offers, and the bytes
//! flow through a pipe when somebody pastes.

const std = @import("std");
const wayland = @import("wayland");
const wl = wayland.server.wl;
const cwl = wayland.client.wl;
const ext = wayland.client.ext;
const wlr = @import("wlroots");

const gpa = std.heap.c_allocator;
const log = std.log.scoped(.clip);

extern "c" fn wl_array_add(array: *wl.Array, size: usize) ?*anyopaque;
extern "c" fn strdup(s: [*:0]const u8) ?[*:0]u8;

/// Offered alongside the real types on the outer side, so that the echo of
/// our own selection is recognised and not mirrored back in.
const marker = "application/x-teleportty-mirror";

/// The two selections are bridged the same way, each on its own.
const Which = enum { clipboard, primary };

pub const Clip = struct {
    seat: *wlr.Seat,
    wl_server: *wl.Server,
    display: *cwl.Display,
    registry: *cwl.Registry,
    host_seat: ?*cwl.Seat = null,
    manager: ?*ext.DataControlManagerV1 = null,
    device: ?*ext.DataControlDeviceV1 = null,

    /// Offers the outer side has announced and not yet assigned or dropped.
    offers: std.ArrayList(*HostOffer) = .empty,
    /// Our stand-in on the outer side for a selection made inside.
    host_source: ?*ext.DataControlSourceV1 = null,
    host_primary: ?*ext.DataControlSourceV1 = null,

    set_selection: wl.Listener(*wlr.Seat) = .init(handleSetSelection),
    set_primary_selection: wl.Listener(*wlr.Seat) = .init(handleSetPrimarySelection),

    /// REMOTE is the outer display (a client-side wl_display).
    pub fn create(wl_server: *wl.Server, seat: *wlr.Seat, remote: *anyopaque) !*Clip {
        const display: *cwl.Display = @ptrCast(remote);
        const clip = try gpa.create(Clip);
        errdefer gpa.destroy(clip);
        clip.* = .{
            .seat = seat,
            .wl_server = wl_server,
            .display = display,
            .registry = try display.getRegistry(),
        };
        clip.registry.setListener(*Clip, registryListener, clip);
        seat.events.set_selection.add(&clip.set_selection);
        seat.events.set_primary_selection.add(&clip.set_primary_selection);
        clip.flush();
        return clip;
    }

    /// Before the seat goes: stop listening to it.
    pub fn deinit(clip: *Clip) void {
        clip.set_selection.link.remove();
        clip.set_primary_selection.link.remove();
        // A mirror of an outer selection talks to the outer connection when
        // it is freed: let it go while that connection is still there.
        clip.dropMirror(.clipboard);
        clip.dropMirror(.primary);
    }

    fn mirrored(clip: *Clip, which: Which) bool {
        return switch (which) {
            .clipboard => if (clip.seat.selection_source) |s| s.impl == &Mirror.impl else false,
            .primary => if (clip.seat.primary_selection_source) |s| s.impl == &PrimaryMirror.impl else false,
        };
    }

    fn dropMirror(clip: *Clip, which: Which) void {
        if (!clip.mirrored(which)) return;
        const serial = clip.wl_server.nextSerial();
        switch (which) {
            .clipboard => clip.seat.setSelection(null, serial),
            .primary => clip.seat.setPrimarySelection(null, serial),
        }
    }

    fn hostSource(clip: *Clip, which: Which) *?*ext.DataControlSourceV1 {
        return switch (which) {
            .clipboard => &clip.host_source,
            .primary => &clip.host_primary,
        };
    }

    fn flush(clip: *Clip) void {
        _ = clip.display.flush();
    }

    fn registryListener(registry: *cwl.Registry, event: cwl.Registry.Event, clip: *Clip) void {
        switch (event) {
            .global => |g| {
                if (std.mem.orderZ(u8, g.interface, cwl.Seat.interface.name) == .eq) {
                    if (clip.host_seat == null) clip.host_seat = registry.bind(g.name, cwl.Seat, 1) catch null;
                } else if (std.mem.orderZ(u8, g.interface, ext.DataControlManagerV1.interface.name) == .eq) {
                    clip.manager = registry.bind(g.name, ext.DataControlManagerV1, 1) catch null;
                }
                clip.bindDevice();
            },
            .global_remove => {},
        }
    }

    fn bindDevice(clip: *Clip) void {
        if (clip.device != null) return;
        const manager = clip.manager orelse return;
        const seat = clip.host_seat orelse return;
        const device = manager.getDataDevice(seat) catch return;
        device.setListener(*Clip, deviceListener, clip);
        clip.device = device;
        clip.flush();
    }

    // ------------------------------------------------ outside -> inside

    fn deviceListener(_: *ext.DataControlDeviceV1, event: ext.DataControlDeviceV1.Event, clip: *Clip) void {
        switch (event) {
            .data_offer => |e| {
                const offer = gpa.create(HostOffer) catch {
                    e.id.destroy();
                    return;
                };
                offer.* = .{ .clip = clip, .offer = e.id };
                e.id.setListener(*HostOffer, HostOffer.listener, offer);
                clip.offers.append(gpa, offer) catch {};
            },
            .selection => |e| clip.hostSelection(.clipboard, e.id),
            .primary_selection => |e| clip.hostSelection(.primary, e.id),
            .finished => {
                if (clip.device) |d| d.destroy();
                clip.device = null;
            },
        }
        clip.flush();
    }

    fn take(clip: *Clip, id: *ext.DataControlOfferV1) ?*HostOffer {
        for (clip.offers.items, 0..) |o, i| {
            if (o.offer == id) {
                _ = clip.offers.swapRemove(i);
                return o;
            }
        }
        return null;
    }

    fn hostSelection(clip: *Clip, which: Which, id: ?*ext.DataControlOfferV1) void {
        const offer = if (id) |i| clip.take(i) else null;
        const o = offer orelse {
            // The outer selection is empty: drop the mirror of it, if that is
            // what the inside currently has.
            clip.dropMirror(which);
            return;
        };
        if (o.ours or o.mimes.items.len == 0) {
            o.destroy();
            return;
        }
        const serial = clip.wl_server.nextSerial();
        switch (which) {
            .clipboard => {
                const mirror = Mirror.create(o) catch return o.destroy();
                clip.seat.setSelection(&mirror.base, serial);
            },
            .primary => {
                const mirror = PrimaryMirror.create(o) catch return o.destroy();
                clip.seat.setPrimarySelection(&mirror.base, serial);
            },
        }
    }

    // ------------------------------------------------ inside -> outside

    fn handleSetSelection(listener: *wl.Listener(*wlr.Seat), _: *wlr.Seat) void {
        const clip: *Clip = @fieldParentPtr("set_selection", listener);
        clip.innerSelection(.clipboard);
    }

    fn handleSetPrimarySelection(listener: *wl.Listener(*wlr.Seat), _: *wlr.Seat) void {
        const clip: *Clip = @fieldParentPtr("set_primary_selection", listener);
        clip.innerSelection(.primary);
    }

    fn innerSelection(clip: *Clip, which: Which) void {
        const device = clip.device orelse return;
        const manager = clip.manager orelse return;

        const slot = clip.hostSource(which);
        if (slot.*) |old| {
            old.destroy();
            slot.* = null;
        }
        defer clip.flush();
        // The mirror of the outer selection is not ours to offer back.
        if (clip.mirrored(which)) return;
        const mime_types = switch (which) {
            .clipboard => if (clip.seat.selection_source) |s| &s.mime_types else return,
            .primary => if (clip.seat.primary_selection_source) |s| &s.mime_types else return,
        };

        const host = manager.createDataSource() catch return;
        const n = mime_types.size / @sizeOf([*:0]u8);
        if (mime_types.data) |data| {
            const types: [*][*:0]u8 = @ptrCast(@alignCast(data));
            for (types[0..n]) |t| host.offer(t);
        }
        host.offer(marker);
        host.setListener(*Clip, sourceListener, clip);
        switch (which) {
            .clipboard => device.setSelection(host),
            .primary => device.setPrimarySelection(host),
        }
        slot.* = host;
    }

    fn sourceListener(source: *ext.DataControlSourceV1, event: ext.DataControlSourceV1.Event, clip: *Clip) void {
        const which: Which = if (clip.host_primary == source) .primary else .clipboard;
        switch (event) {
            .send => |e| {
                if (clip.hostSource(which).* == source and !clip.mirrored(which) and
                    std.mem.orderZ(u8, e.mime_type, marker) != .eq)
                {
                    // Both take the descriptor and close it once handed over.
                    switch (which) {
                        .clipboard => if (clip.seat.selection_source) |s| return s.send(e.mime_type, e.fd),
                        .primary => if (clip.seat.primary_selection_source) |s| return s.send(e.mime_type, e.fd),
                    }
                }
                _ = std.c.close(e.fd);
            },
            .cancelled => {
                const slot = clip.hostSource(which);
                if (slot.* == source) slot.* = null;
                source.destroy();
                clip.flush();
            },
        }
    }
};

/// One offer of the outer compositor and the types it comes in.
const HostOffer = struct {
    clip: *Clip,
    offer: *ext.DataControlOfferV1,
    mimes: std.ArrayList([:0]u8) = .empty,
    ours: bool = false,

    fn listener(_: *ext.DataControlOfferV1, event: ext.DataControlOfferV1.Event, offer: *HostOffer) void {
        switch (event) {
            .offer => |e| {
                const mime = std.mem.span(e.mime_type);
                if (std.mem.eql(u8, mime, marker)) {
                    offer.ours = true;
                    return;
                }
                const copy = gpa.dupeSentinel(u8, mime, 0) catch return;
                offer.mimes.append(gpa, copy) catch gpa.free(copy);
            },
        }
    }

    /// Fills the type list of a source that stands in for this offer.
    fn copyMimes(offer: *HostOffer, array: *wl.Array) void {
        for (offer.mimes.items) |m| {
            // wlroots frees these with free().
            const copy = strdup(m.ptr) orelse continue;
            const slot: *[*:0]u8 = @ptrCast(@alignCast(wl_array_add(array, @sizeOf([*:0]u8)) orelse {
                std.c.free(copy);
                continue;
            }));
            slot.* = copy;
        }
    }

    fn destroy(offer: *HostOffer) void {
        offer.offer.destroy();
        for (offer.mimes.items) |m| gpa.free(m);
        offer.mimes.deinit(gpa);
        offer.clip.flush();
        gpa.destroy(offer);
    }
};

/// The outer clipboard as a selection source inside.
const Mirror = struct {
    base: wlr.DataSource,
    offer: *HostOffer,

    const impl: wlr.DataSource.Impl = .{
        .send = send,
        .accept = null,
        .destroy = destroy,
        .dnd_drop = null,
        .dnd_finish = null,
        .dnd_action = null,
    };

    fn create(offer: *HostOffer) !*Mirror {
        const mirror = try gpa.create(Mirror);
        mirror.* = .{ .base = undefined, .offer = offer };
        mirror.base.init(&impl);
        offer.copyMimes(&mirror.base.mime_types);
        return mirror;
    }

    fn send(source: *wlr.DataSource, mime_type: [*:0]const u8, fd: i32) callconv(.c) void {
        const mirror: *Mirror = @fieldParentPtr("base", source);
        mirror.offer.offer.receive(mime_type, fd);
        mirror.offer.clip.flush();
        _ = std.c.close(fd);
    }

    fn destroy(source: *wlr.DataSource) callconv(.c) void {
        const mirror: *Mirror = @fieldParentPtr("base", source);
        mirror.offer.destroy();
        gpa.destroy(mirror);
    }
};

/// The outer primary selection as a primary selection source inside.
const PrimaryMirror = struct {
    base: wlr.PrimarySelectionSource,
    offer: *HostOffer,

    const impl: wlr.PrimarySelectionSource.Impl = .{
        .send = send,
        .destroy = destroy,
    };

    fn create(offer: *HostOffer) !*PrimaryMirror {
        const mirror = try gpa.create(PrimaryMirror);
        mirror.* = .{ .base = undefined, .offer = offer };
        mirror.base.init(&impl);
        offer.copyMimes(&mirror.base.mime_types);
        return mirror;
    }

    fn send(source: *wlr.PrimarySelectionSource, mime_type: [*:0]const u8, fd: c_int) callconv(.c) void {
        const mirror: *PrimaryMirror = @fieldParentPtr("base", source);
        mirror.offer.offer.receive(mime_type, fd);
        mirror.offer.clip.flush();
        _ = std.c.close(fd);
    }

    fn destroy(source: *wlr.PrimarySelectionSource) callconv(.c) void {
        const mirror: *PrimaryMirror = @fieldParentPtr("base", source);
        mirror.offer.destroy();
        gpa.destroy(mirror);
    }
};
