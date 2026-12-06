//! Text and flat drawing for the compositor's own chrome (the tab bar):
//! fcft rasterises, pixman composites, and the result is a wlr.Buffer the
//! scene graph can show. fcft is foot's font library, so it is already loaded
//! on a machine that runs foot.

const std = @import("std");
const pixman = @import("pixman");
const wlr = @import("wlroots");

const gpa = std.heap.c_allocator;

// ---------------------------------------------------------------- fcft (C)

const FcftFont = extern struct {
    name: ?[*:0]const u8,
    height: c_int,
    descent: c_int,
    ascent: c_int,
    max_advance: extern struct { x: c_int, y: c_int },
    underline: extern struct { position: c_int, thickness: c_int },
    strikeout: extern struct { position: c_int, thickness: c_int },
    antialias: bool,
    subpixel: c_int,
};

const FcftGlyph = extern struct {
    cp: u32,
    cols: c_int,
    font_name: ?[*:0]const u8,
    pix: *pixman.Image,
    x: c_int,
    y: c_int,
    width: c_int,
    height: c_int,
    advance: extern struct { x: c_int, y: c_int },
    is_color_glyph: bool,
};

extern fn fcft_init(colorize: c_int, do_syslog: bool, log_level: c_int) bool;
extern fn fcft_from_name(count: usize, names: [*]const [*:0]const u8, attributes: ?[*:0]const u8) ?*FcftFont;
extern fn fcft_destroy(font: *FcftFont) void;
extern fn fcft_rasterize_char_utf32(font: *FcftFont, cp: u32, subpixel: c_int) ?*const FcftGlyph;

const subpixel_none = 1;

var fcft_ready = false;

pub const Font = struct {
    f: *FcftFont,

    /// NAME is a fontconfig pattern ("sans:size=10"); DPI carries the output scale.
    pub fn load(name: [*:0]const u8, dpi: u32) !Font {
        if (!fcft_ready) {
            if (!fcft_init(0, false, 1)) return error.FcftInitFailed;
            fcft_ready = true;
        }
        var attrs: [32]u8 = undefined;
        const a = try std.fmt.bufPrintSentinel(&attrs, "dpi={d}", .{dpi}, 0);
        const names = [_][*:0]const u8{name};
        const f = fcft_from_name(1, &names, a.ptr) orelse return error.FontNotFound;
        return .{ .f = f };
    }

    pub fn deinit(font: Font) void {
        fcft_destroy(font.f);
    }

    pub fn height(font: Font) i32 {
        return font.f.height;
    }

    fn glyph(font: Font, cp: u32) ?*const FcftGlyph {
        return fcft_rasterize_char_utf32(font.f, cp, subpixel_none);
    }

    /// Width in pixels of the first MAX_BYTES of TEXT that fit in LIMIT pixels,
    /// and how many bytes that is.
    pub fn measure(font: Font, text: []const u8, limit: i32) struct { width: i32, bytes: usize } {
        var w: i32 = 0;
        var it = std.unicode.Utf8View.initUnchecked(text).iterator();
        var used: usize = 0;
        while (it.nextCodepointSlice()) |slice| {
            const cp = std.unicode.utf8Decode(slice) catch 0xfffd;
            const adv = if (font.glyph(cp)) |g| g.advance.x else 0;
            if (w + adv > limit) break;
            w += adv;
            used += slice.len;
        }
        return .{ .width = w, .bytes = used };
    }
};

// ---------------------------------------------------------------- canvas

pub const Rgb = struct {
    r: u8,
    g: u8,
    b: u8,

    pub fn hex(v: u24) Rgb {
        return .{ .r = @truncate(v >> 16), .g = @truncate(v >> 8), .b = @truncate(v) };
    }

    pub fn floats(c: Rgb, alpha: f32) [4]f32 {
        return .{
            @as(f32, @floatFromInt(c.r)) / 255.0 * alpha,
            @as(f32, @floatFromInt(c.g)) / 255.0 * alpha,
            @as(f32, @floatFromInt(c.b)) / 255.0 * alpha,
            alpha,
        };
    }

    fn pix(c: Rgb) pixman.Color {
        return .{
            .red = @as(u16, c.r) * 257,
            .green = @as(u16, c.g) * 257,
            .blue = @as(u16, c.b) * 257,
            .alpha = 0xffff,
        };
    }
};

const drm_format_argb8888: u32 = 0x34325241;

/// A CPU buffer wlroots can read, with a pixman image over the same memory.
pub const Canvas = struct {
    base: wlr.Buffer,
    data: []u32,
    image: *pixman.Image,
    width: i32,
    height: i32,

    const impl: wlr.Buffer.Impl = .{
        .destroy = destroy,
        .get_dmabuf = null,
        .get_shm = null,
        .begin_data_ptr_access = beginAccess,
        .end_data_ptr_access = endAccess,
    };

    pub fn create(width: i32, height: i32) !*Canvas {
        const w: usize = @intCast(@max(width, 1));
        const h: usize = @intCast(@max(height, 1));
        const canvas = try gpa.create(Canvas);
        errdefer gpa.destroy(canvas);
        const data = try gpa.alloc(u32, w * h);
        errdefer gpa.free(data);
        @memset(data, 0);
        const image = pixman.Image.createBitsNoClear(
            .a8r8g8b8,
            @intCast(w),
            @intCast(h),
            data.ptr,
            @intCast(w * 4),
        ) orelse return error.OutOfMemory;
        canvas.* = .{
            .base = undefined,
            .data = data,
            .image = image,
            .width = @intCast(w),
            .height = @intCast(h),
        };
        canvas.base.init(&impl, @intCast(w), @intCast(h));
        return canvas;
    }

    /// Hand the canvas to its consumers: it is freed when the last lock goes.
    pub fn drop(canvas: *Canvas) void {
        canvas.base.drop();
    }

    fn destroy(buffer: *wlr.Buffer) callconv(.c) void {
        const canvas: *Canvas = @fieldParentPtr("base", buffer);
        _ = canvas.image.unref();
        gpa.free(canvas.data);
        gpa.destroy(canvas);
    }

    fn beginAccess(buffer: *wlr.Buffer, _: u32, data: **anyopaque, format: *u32, stride: *usize) callconv(.c) bool {
        const canvas: *Canvas = @fieldParentPtr("base", buffer);
        data.* = @ptrCast(canvas.data.ptr);
        format.* = drm_format_argb8888;
        stride.* = @as(usize, @intCast(canvas.width)) * 4;
        return true;
    }

    fn endAccess(_: *wlr.Buffer) callconv(.c) void {}

    pub fn fill(canvas: *Canvas, x: i32, y: i32, w: i32, h: i32, color: Rgb) void {
        if (w <= 0 or h <= 0) return;
        const box = [_]pixman.Box32{.{ .x1 = x, .y1 = y, .x2 = x + w, .y2 = y + h }};
        _ = pixman.Image.fillBoxes(.src, canvas.image, &color.pix(), 1, &box);
    }

    /// Draw TEXT with its baseline box starting at X, vertically centred in
    /// [Y, Y+H). Stops before MAX_X. Returns the x after the last glyph.
    pub fn text(canvas: *Canvas, font: Font, str: []const u8, x: i32, y: i32, h: i32, max_x: i32, color: Rgb) i32 {
        const solid = pixman.Image.createSolidFill(&color.pix()) orelse return x;
        defer _ = solid.unref();
        const baseline = y + @divTrunc(h - font.f.height, 2) + font.f.ascent;
        var pen = x;
        var it = std.unicode.Utf8View.initUnchecked(str).iterator();
        while (it.nextCodepointSlice()) |slice| {
            const cp = std.unicode.utf8Decode(slice) catch 0xfffd;
            const g = font.glyph(cp) orelse continue;
            if (pen + g.advance.x > max_x) break;
            const gx = pen + g.x;
            const gy = baseline - g.y;
            if (g.is_color_glyph) {
                pixman.Image.composite32(.over, g.pix, null, canvas.image, 0, 0, 0, 0, gx, gy, g.width, g.height);
            } else {
                pixman.Image.composite32(.over, solid, g.pix, canvas.image, 0, 0, 0, 0, gx, gy, g.width, g.height);
            }
            pen += g.advance.x;
        }
        return pen;
    }
};
