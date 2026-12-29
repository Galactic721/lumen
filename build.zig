const std = @import("std");

const ProtocolSpec = struct {
    name: []const u8,
    header_name: []const u8,
    source_name: []const u8,
    option_flag: ?[]const u8,
    candidates: []const []const u8,
};

fn findExistingFile(io: std.Io, candidates: []const []const u8) ?[]const u8 {
    for (candidates) |p| {
        std.Io.Dir.cwd().access(io, p, .{}) catch continue;
        return p;
    }
    return null;
}

fn dirHasFile(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const io = b.graph.io;

    const codecs_dir_opt = b.option([]const u8, "codecs-dir", "Prefix containing static codec libs built by scripts/build-codecs.sh") orelse "build/codecs";
    const enable_avif = b.option(bool, "avif", "Enable optional AVIF decoding via dav1d") orelse false;
    const enable_jxl = b.option(bool, "jxl", "Enable optional JPEG XL decoding via libjxl") orelse false;

    const vendored_tj = b.fmt("{s}/lib/libturbojpeg.a", .{codecs_dir_opt});
    const vendored_png = b.fmt("{s}/lib/libpng16.a", .{codecs_dir_opt});
    const vendored_webp = b.fmt("{s}/lib/libwebpdecoder.a", .{codecs_dir_opt});
    const vendored_include = b.fmt("{s}/include", .{codecs_dir_opt});
    const has_vendored_codecs = dirHasFile(io, vendored_tj) and dirHasFile(io, vendored_png) and dirHasFile(io, vendored_webp);

    // Check system pkg-config availability via exit code when vendored codecs are absent.
    const mock_decoders_default = !has_vendored_codecs and blk: {
        var code: u8 = 0;
        _ = b.runAllowFail(&.{ "pkg-config", "--exists", "libturbojpeg", "libpng", "libwebp" }, &code, .ignore) catch break :blk true;
        break :blk code != 0;
    };
    const mock_decoders = b.option(bool, "mock-decoders", "Use procedural mock image decoders instead of C codec libraries") orelse mock_decoders_default;

    // Locate Wayland protocol XMLs: prefer standard wayland-protocols dir, fall back to qt6 bundled protocols.
    const xdg_shell_xml = findExistingFile(io, &.{
        "/usr/share/wayland-protocols/stable/xdg-shell/xdg-shell.xml",
        "/usr/local/share/wayland-protocols/stable/xdg-shell/xdg-shell.xml",
        "/usr/share/qt6/wayland/protocols/xdg-shell/xdg-shell.xml",
    }) orelse @panic("xdg-shell.xml not found (install wayland-protocols)");

    const optional_protocols = [_]ProtocolSpec{
        .{
            .name = "viewporter",
            .header_name = "viewporter-client-protocol.h",
            .source_name = "viewporter-protocol.c",
            .option_flag = "has_viewporter",
            .candidates = &.{
                "/usr/share/wayland-protocols/stable/viewporter/viewporter.xml",
                "/usr/local/share/wayland-protocols/stable/viewporter/viewporter.xml",
                "/usr/share/qt6/wayland/protocols/viewporter/viewporter.xml",
            },
        },
        .{
            .name = "fractional-scale-v1",
            .header_name = "fractional-scale-v1-client-protocol.h",
            .source_name = "fractional-scale-v1-protocol.c",
            .option_flag = "has_fractional_scale",
            .candidates = &.{
                "/usr/share/wayland-protocols/staging/fractional-scale/fractional-scale-v1.xml",
                "/usr/local/share/wayland-protocols/staging/fractional-scale/fractional-scale-v1.xml",
                "/usr/share/qt6/wayland/protocols/fractional-scale/fractional-scale-v1.xml",
            },
        },
        .{
            .name = "xdg-decoration-unstable-v1",
            .header_name = "xdg-decoration-unstable-v1-client-protocol.h",
            .source_name = "xdg-decoration-unstable-v1-protocol.c",
            .option_flag = "has_xdg_decoration",
            .candidates = &.{
                "/usr/share/wayland-protocols/unstable/xdg-decoration/xdg-decoration-unstable-v1.xml",
                "/usr/local/share/wayland-protocols/unstable/xdg-decoration/xdg-decoration-unstable-v1.xml",
                "/usr/share/qt6/wayland/protocols/xdg-decoration/xdg-decoration-unstable-v1.xml",
            },
        },
        .{
            .name = "pointer-gestures-unstable-v1",
            .header_name = "pointer-gestures-unstable-v1-client-protocol.h",
            .source_name = "pointer-gestures-unstable-v1-protocol.c",
            .option_flag = "has_pointer_gestures",
            .candidates = &.{
                "/usr/share/wayland-protocols/unstable/pointer-gestures/pointer-gestures-unstable-v1.xml",
                "/usr/local/share/wayland-protocols/unstable/pointer-gestures/pointer-gestures-unstable-v1.xml",
                "/usr/share/qt6/wayland/protocols/pointer-gestures/pointer-gestures-unstable-v1.xml",
            },
        },
    };

    const options = b.addOptions();
    options.addOption(bool, "mock_decoders", mock_decoders);
    options.addOption(bool, "enable_avif", enable_avif);
    options.addOption(bool, "enable_jxl", enable_jxl);
    options.addOption([]const u8, "version", "0.1.2");

    // Generate Wayland client protocol headers and C glue into .zig-cache via wayland-scanner.
    const wf = b.addWriteFiles();
    const xdg_hdr_cmd = b.addSystemCommand(&.{ "wayland-scanner", "client-header", xdg_shell_xml });
    const xdg_hdr = xdg_hdr_cmd.addOutputFileArg("xdg-shell-client-protocol.h");
    _ = wf.addCopyFile(xdg_hdr, "xdg-shell-client-protocol.h");

    const xdg_src_cmd = b.addSystemCommand(&.{ "wayland-scanner", "private-code", xdg_shell_xml });
    const xdg_src = xdg_src_cmd.addOutputFileArg("xdg-shell-protocol.c");

    var generated_sources: std.ArrayList(std.Build.LazyPath) = .empty;
    defer generated_sources.deinit(b.allocator);
    generated_sources.append(b.allocator, xdg_src) catch @panic("oom");

    for (optional_protocols) |spec| {
        if (findExistingFile(io, spec.candidates)) |xml_path| {
            const h_cmd = b.addSystemCommand(&.{ "wayland-scanner", "client-header", xml_path });
            const h_file = h_cmd.addOutputFileArg(spec.header_name);
            _ = wf.addCopyFile(h_file, spec.header_name);

            const c_cmd = b.addSystemCommand(&.{ "wayland-scanner", "private-code", xml_path });
            const c_file = c_cmd.addOutputFileArg(spec.source_name);
            generated_sources.append(b.allocator, c_file) catch @panic("oom");

            if (spec.option_flag) |flag| options.addOption(bool, flag, true);
        } else {
            if (spec.option_flag) |flag| options.addOption(bool, flag, false);
        }
    }

    const gen_include_dir = wf.getDirectory();

    var shim_flags: std.ArrayList([]const u8) = .empty;
    defer shim_flags.deinit(b.allocator);
    shim_flags.appendSlice(b.allocator, &.{ "-O2", "-Wall", "-Wextra" }) catch @panic("oom");
    if (findExistingFile(io, optional_protocols[0].candidates) != null) shim_flags.append(b.allocator, "-DLUMEN_HAS_VIEWPORTER=1") catch @panic("oom");
    if (findExistingFile(io, optional_protocols[1].candidates) != null) shim_flags.append(b.allocator, "-DLUMEN_HAS_FRACTIONAL_SCALE=1") catch @panic("oom");
    if (findExistingFile(io, optional_protocols[2].candidates) != null) shim_flags.append(b.allocator, "-DLUMEN_HAS_XDG_DECORATION=1") catch @panic("oom");
    if (findExistingFile(io, optional_protocols[3].candidates) != null) shim_flags.append(b.allocator, "-DLUMEN_HAS_POINTER_GESTURES=1") catch @panic("oom");

    const is_release = optimize == .fast or optimize == .small;
    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .strip = is_release,
    });
    exe_mod.addOptions("build_options", options);
    exe_mod.addIncludePath(b.path("src"));
    exe_mod.addIncludePath(gen_include_dir);
    exe_mod.addCSourceFile(.{
        .file = b.path("src/wl_gl_shim.c"),
        .flags = shim_flags.items,
    });

    for (generated_sources.items) |src_file| {
        exe_mod.addCSourceFile(.{
            .file = src_file,
            .flags = &.{"-O2"},
        });
    }

    // Native Wayland + EGL + OpenGL ES 3.0 + xkbcommon (zero GTK/Qt/SDL/GLFW).
    exe_mod.linkSystemLibrary("wayland-client", .{});
    exe_mod.linkSystemLibrary("wayland-egl", .{});
    exe_mod.linkSystemLibrary("egl", .{});
    exe_mod.linkSystemLibrary("glesv2", .{});
    exe_mod.linkSystemLibrary("xkbcommon", .{});

    attachCodecs(b, exe_mod, mock_decoders, has_vendored_codecs, codecs_dir_opt, vendored_include, vendored_tj, vendored_png, vendored_webp, enable_avif, enable_jxl);

    const exe = b.addExecutable(.{
        .name = "lumen",
        .root_module = exe_mod,
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run lumen");
    run_step.dependOn(&run_cmd.step);

    // Unit + codec tests module (no Wayland/EGL runtime required to execute `zig build test`).
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    test_mod.addOptions("build_options", options);
    test_mod.addIncludePath(b.path("src"));
    test_mod.addIncludePath(gen_include_dir);
    attachCodecs(b, test_mod, mock_decoders, has_vendored_codecs, codecs_dir_opt, vendored_include, vendored_tj, vendored_png, vendored_webp, enable_avif, enable_jxl);

    const unit_tests = b.addTest(.{
        .root_module = test_mod,
    });
    if (!mock_decoders) {
        unit_tests.use_llvm = true;
        unit_tests.use_lld = true;
    }
    const run_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run automated test suite");
    test_step.dependOn(&run_tests.step);
}

fn attachCodecs(
    b: *std.Build,
    mod: *std.Build.Module,
    mock_decoders: bool,
    has_vendored_codecs: bool,
    codecs_dir_opt: []const u8,
    vendored_include: []const u8,
    vendored_tj: []const u8,
    vendored_png: []const u8,
    vendored_webp: []const u8,
    enable_avif: bool,
    enable_jxl: bool,
) void {
    if (mock_decoders) return;

    if (has_vendored_codecs) {
        mod.addIncludePath(b.path(vendored_include));
        mod.addCSourceFile(.{
            .file = b.path("src/codecs_shim.c"),
            .flags = &.{ "-O2", "-Wall", "-Wextra" },
        });
        mod.addObjectFile(b.path(vendored_tj));
        mod.addObjectFile(b.path(vendored_png));
        mod.addObjectFile(b.path(vendored_webp));
        const demux_path = b.fmt("{s}/lib/libwebpdemux.a", .{codecs_dir_opt});
        if (dirHasFile(b.graph.io, demux_path)) {
            mod.addObjectFile(b.path(demux_path));
        }
        mod.linkSystemLibrary("z", .{});
        mod.linkSystemLibrary("m", .{});
        mod.linkSystemLibrary("pthread", .{});
    } else {
        mod.addCSourceFile(.{
            .file = b.path("src/codecs_shim.c"),
            .flags = &.{ "-O2", "-Wall", "-Wextra" },
        });
        mod.linkSystemLibrary("libturbojpeg", .{});
        mod.linkSystemLibrary("libpng", .{});
        mod.linkSystemLibrary("libwebp", .{});
        mod.linkSystemLibrary("z", .{});
        mod.linkSystemLibrary("m", .{});
    }

    if (enable_avif) {
        mod.linkSystemLibrary("dav1d", .{});
    }
    if (enable_jxl) {
        mod.linkSystemLibrary("libjxl", .{});
    }
}
