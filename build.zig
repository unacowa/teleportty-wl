const std = @import("std");

const Scanner = @import("wayland").Scanner;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const scanner = Scanner.create(b, .{});
    scanner.addSystemProtocol("stable/xdg-shell/xdg-shell.xml");
    scanner.addSystemProtocol("stable/tablet/tablet-v2.xml");
    scanner.addSystemProtocol("staging/color-management/color-management-v1.xml");
    scanner.addSystemProtocol("unstable/xdg-decoration/xdg-decoration-unstable-v1.xml");
    scanner.addSystemProtocol("unstable/text-input/text-input-unstable-v3.xml");
    scanner.addSystemProtocol("staging/ext-data-control/ext-data-control-v1.xml");
    scanner.addSystemProtocol("stable/viewporter/viewporter.xml");
    scanner.addSystemProtocol("staging/fractional-scale/fractional-scale-v1.xml");
    scanner.addSystemProtocol("staging/xdg-activation/xdg-activation-v1.xml");
    scanner.addSystemProtocol("staging/ext-background-effect/ext-background-effect-v1.xml");
    scanner.addSystemProtocol("staging/xdg-session-management/xdg-session-management-v1.xml");
    scanner.addCustomProtocol(b.path("protocol/virtual-keyboard-unstable-v1.xml"));

    // These versions only steer Zig code generation; wlroots decides what is served.
    scanner.generate("wl_compositor", 4);
    scanner.generate("wl_subcompositor", 1);
    scanner.generate("wl_shm", 1);
    scanner.generate("wl_output", 4);
    scanner.generate("wl_seat", 7);
    scanner.generate("wl_data_device_manager", 3);
    scanner.generate("xdg_wm_base", 3);
    scanner.generate("zwp_tablet_manager_v2", 1);
    scanner.generate("wp_color_manager_v1", 2);
    scanner.generate("zxdg_decoration_manager_v1", 1);
    scanner.generate("zwp_text_input_manager_v3", 1);
    scanner.generate("zwp_virtual_keyboard_manager_v1", 1);
    scanner.generate("ext_data_control_manager_v1", 1);
    scanner.generate("wp_viewporter", 1);
    scanner.generate("wp_fractional_scale_manager_v1", 1);
    scanner.generate("xdg_activation_v1", 1);
    scanner.generate("ext_background_effect_manager_v1", 1);
    scanner.generate("xdg_session_manager_v1", 1);

    const wayland = b.createModule(.{ .root_source_file = scanner.result });
    const xkbcommon = b.dependency("xkbcommon", .{}).module("xkbcommon");
    const pixman = b.dependency("pixman", .{}).module("pixman");
    const wlroots = b.dependency("wlroots", .{}).module("wlroots");

    wlroots.addImport("wayland", wayland);
    wlroots.addImport("xkbcommon", xkbcommon);
    wlroots.addImport("pixman", pixman);
    // The pkg-config include path has to reach the wlroots module's C translation.
    wlroots.resolved_target = target;
    wlroots.linkSystemLibrary("wlroots-0.20", .{});


    // -Drelease: the version as it is (a build without it is "X.Y.Z-dev"
    // and never looks for updates).
    // -Ddev=N: a development build that is published, "X.Y.Z-dev.N" (N: the
    // number of commits it was built from, so a later one has a higher N).
    const options = b.addOptions();
    options.addOption(bool, "release", b.option(bool, "release", "a build for a release") orelse false);
    options.addOption(u32, "dev", b.option(u32, "dev", "the number of a published development build") orelse 0);

    const exe = b.addExecutable(.{
        .name = "teleportty-wl",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    exe.root_module.addImport("wayland", wayland);
    exe.root_module.addImport("xkbcommon", xkbcommon);
    exe.root_module.addImport("pixman", pixman);
    exe.root_module.addImport("wlroots", wlroots);
    exe.root_module.linkSystemLibrary("wayland-server", .{});
    exe.root_module.linkSystemLibrary("wayland-client", .{});
    exe.root_module.linkSystemLibrary("xkbcommon", .{});
    exe.root_module.linkSystemLibrary("pixman-1", .{});
    // fcft.pc requires tllist.pc, a build-only header package; link by name.
    exe.root_module.linkSystemLibrary("fcft", .{ .use_pkg_config = .no });

    b.installArtifact(exe);

    // The cryptography of shared workspaces: nostr/ (Rust), a static
    // library of pure functions (see nostr/src/lib.rs). Needs cargo.
    const cargo = b.addSystemCommand(&.{ "cargo", "build", "--release", "--manifest-path" });
    cargo.addFileArg(b.path("nostr/Cargo.toml"));
    cargo.has_side_effects = true;
    exe.step.dependOn(&cargo.step);
    exe.root_module.addOptions("build_options", options);
    exe.root_module.addObjectFile(b.path("nostr/target/release/libteleportty_nostr.a"));
    exe.root_module.linkSystemLibrary("gcc_s", .{ .use_pkg_config = .no });
    exe.root_module.linkSystemLibrary("m", .{ .use_pkg_config = .no });
    // (libcurl, for the WebSockets to the relays, is loaded at run time by
    // the `teleportty-wl sync` child only: see relay.zig.)

    const run = b.addRunArtifact(exe);
    b.step("run", "Run teleportty-wl").dependOn(&run.step);
}
