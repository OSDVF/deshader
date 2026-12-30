// Copyright (C) 2025  Ondřej Sabela
//
// SPDX-License-Identifier: LicenseRef-MITNC-1.1
// Rights-Reserved: TDM reserved under EU 2019/790 Art. 4(3), subject to LICENSE
//
// This file is part of Deshader and is licensed under the
// MIT + No Capture License (MITNC-1.1). See LICENSE.md for details.

const std = @import("std");
const builtin = @import("builtin");
const compress = @import("compress");
const positron_sdk = @import("positron");
const zlinter = @import("zlinter");
const Dependencies = @import("bootstrap/dependencies.zig");
const generate_stubs = @import("bootstrap/generate_stubs.zig");
const list_gl_procs = @import("bootstrap/list_gl_procs.zig");
const Options = @import("bootstrap/options.zig");
const replace_icon = @import("bootstrap/replace_icon.zig");
const ctregex = @import("libs/ctregex/ctregex.zig");
const arch = @import("src/common/arch.zig");

const String = []const u8;

const log = std.log.scoped(.DeshaderBuild);
// https://developer.apple.com/documentation/macos-release-notes/macos-big-sur-11_0_1-release-notes#Kernel
const has_dylib_cache = builtin.target.os.isAtLeast(.macos, .{ .major = 11, .minor = 0, .patch = 1 }) orelse false;
var dependencies_step: Dependencies = undefined;
var build_options: Options = undefined;

pub fn build(b: *std.Build) !void {
    var target = b.standardTargetOptions(.{});
    const optimize: std.lang.Optimize = switch (b.graph.release_mode) {
        .any => .safe,
        .fast => .fast,
        .safe => .safe,
        .small => .small,
        .off => .debug,
    };

    const target_target = target.result.os.tag;
    const gl_lib_names: []const String = switch (target_target) {
        .windows => &[_]String{"opengl32.dll"},
        .macos => &.{ "System/Library/Frameworks/OpenGL.framework/OpenGL", "System/Library/Frameworks/OpenGL.framework/Libraries/libGL.dylib" },
        else => &[_]String{ "libGLX.so.0", "libEGL.so" },
    };
    const system32 = "C:/Windows/System32/";

    // do not deinit env, because it will be used in DependeciesStep in make phase
    const host_libs_location = switch (target_target) {
        .windows => if (builtin.os.tag == .windows) system32 else try winepath(b.allocator, b.graph.io, system32, false),
        .macos => if (builtin.os.tag == .macos)
            "/"
        else
            pathExists(b.graph.io, "/usr/libexec/darling/") orelse
                pathExists(b.graph.io, "/usr/local/libexec/darling/") orelse
                return error.NoDarling,
        else => getLdConfigPath(b),
    };

    const gl_symbol_prefixes: []const String = switch (target_target) {
        .windows => &.{ "wgl", "gl" },
        .linux => &.{ "glX", "egl", "gl" },
        .macos => &.{ "CGL", "gl" },
        else => &.{"gl"},
    };
    const vulkan_lib_name = switch (target_target) {
        .windows => "vulkan-1.dll",
        .macos => "libvulkan.dylib",
        else => "libvulkan.so",
    };

    // Compilation options
    const default_traces = (target_target != .windows or builtin.os.tag == .windows) and (optimize == .debug or optimize == .safe);
    // important! keep tracing support synced for Deshader Library and Launcher, because there are casts from error aware functions to anyopaque,
    const option_traces = b.option(bool, "traces", "Enable error traces (implicit for debug mode)") orelse default_traces;
    const option_llvm = b.option(bool, "llvm", "Use LLVM for native code generation (default yes)") orelse true;
    const option_stack_check = (b.option(bool, "stackCheck", "Enable stack checking (implicit for debug mode, not supported for Windows, ARM)") //
        orelse //
            (optimize == .debug)) and (target_target != .windows and target.result.cpu.arch != .arm and option_llvm);
    const otype = b.option(Options.OutputType, "otype", "Compiler output type. Use None for check for errors only.") orelse
        b.option(Options.OutputType, "type", "Alias of otype") orelse .default;

    build_options = Options{
        .custom_library = b.option([]const String, "customLibrary", "Names of additional libraries to intercept"),
        .editor = b.option(bool, "editor", "Include VSCode editor in Deshader Launcher (default yes)") orelse true,
        .force_host_libs = b.option(
            bool,
            "forceHostLibs",
            "Force linking dynamic libraries from host system even if cross-compiling (default no)",
        ) orelse false,
        .dependencies = b.option(
            bool,
            "dependencies",
            "Build externally-managed dependencies (libs, editor, extension...) (default yes)",
        ) orelse true,
        .ignore_missing = b.option(
            bool,
            "ignoreMissing",
            "Ignore missing VK and GL libraries. GLX, EGL and VK will be required by default",
        ) orelse false,
        .include = b.option(
            String,
            "include",
            "Path to directory with additional headers to include",
        ),
        .lib_assert = b.option(
            bool,
            "libAssert",
            "Include assertions in VCPKG libraries (implicit for debug and release safe)",
        ) orelse (optimize == .debug or optimize == .safe),
        .lib_debug = b.option(bool, "libDebug", "Include debug information in VCPKG libraries") orelse (optimize == .debug),
        .lib_dir = b.option(String, "lib", "Path to directory with additional libraries to link"),
        .lib_linkage = b.option(
            std.lang.LinkMode,
            "libLinkage",
            "Select linkage type for VCPKG libraries. (default dynamic for OSX and Windows, static for Linux)",
        ) orelse if (target_target == .windows) std.lang.LinkMode.dynamic else std.lang.LinkMode.static,
        .linkage = b.option(
            std.lang.LinkMode,
            "linkage",
            "Select linkage type for deshader library. Cannot be combined with -Dotype.",
        ) orelse .dynamic,
        .llvm = option_llvm,
        .log_intercept = b.option(
            bool,
            "logInterception",
            "Log intercepted GL and VK procedure list and loader errors to stdout (adds several MB to library size)",
        ) orelse false,
        .log_level = b.option(Options.Level, "logLevel", "Set log level for the build") orelse .default,
        .memory_safety = b.option(
            u32,
            "memorySafety",
            "Number of frames in memory leak backtrace (default 7 for debug, no memory safety for release mode)",
        ) orelse
            if (optimize == .debug) 5 else null,
        .output = otype,
        .sanitize = b.option(std.zig.SanitizeC, "sanitize", "Enable sanitizers (implicit for debug mode)") orelse if (default_traces) .full else .off,
        .sdk = b.option(String, "sdk", "SDK path (macOS only, defaults to the one selected by xcode-select)"),
        .stack_check = option_stack_check,
        .stack_protector = b.option(bool, "stackProtector", "Enable stack protector (implicit for debug mode)") orelse
            option_stack_check,
        .strip = b.option(bool, "strip", "Strip debug symbols from the library (implicit for release fast and minimal mode)") orelse
            (otype == .none) or (optimize != .debug and optimize != .safe),
        .system_glew = b.option(bool, "sGLEW", "Force usage of system-supplied GLEW library (VCPKG has priority otherwise)") orelse false,
        .system_glfw = b.option(bool, "sGLFW3", "Force usage of system-supplied GLFW3 library (VCPKG has priority otherwise)") orelse false,
        .system_glslang = b.option(bool, "sGLSLang", "Force usage of system-supplied GLSLang library (VCPKG has priority otherwise)") orelse false,
        .traces = option_traces,
        .triplet = b.option(String, "triplet", "VCPKG triplet to use for dependencies") orelse
            try arch.targetToVcpkgTriplet(b.allocator, target.result),
        .valgrind = b.option(
            bool,
            "valgrind",
            "Enable valgrind support (implicit for debug mode, not supported for macos, ARM, and msvc target)",
        ) orelse (option_traces and target.result.abi != .msvc and target_target != .macos and target.result.cpu.arch != .arm),
        .unwind = b.option(std.lang.UnwindTables, "unwind", "Enable unwind tables (implicit for debug mode)"),
    };

    // Deshader library
    if (build_options.output == .c_lang) {
        target.result.ofmt = .c;
        target.query.ofmt = .c;
    }

    const deshader_module = b.addModule("deshader", .{
        .error_tracing = build_options.traces,
        .link_libc = true,
        .optimize = optimize,
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .strip = build_options.strip,
        .unwind_tables = build_options.unwind,
        .sanitize_c = build_options.sanitize,
        .stack_check = build_options.stack_check,
        .valgrind = build_options.valgrind,
    });

    const deshader_lib = b.addLibrary(.{
        .name = "deshader",
        .root_module = deshader_module,
        .linkage = build_options.linkage,
    });
    deshader_lib.use_llvm = option_llvm;
    const deshader_lib_name = try std.mem.concat(
        b.allocator,
        u8,
        &.{ if (target_target == .windows) "" else "lib", deshader_lib.name, target_target.dynamicLibSuffix() },
    );
    const deshader_lib_cmd = b.step("deshader", "Install deshader library");

    deshader_module.addLibraryPath(b.graph.cwdRelativePath(host_libs_location));
    const system_framwork_path = b.graph.cwdRelativePath("/System/Library/Frameworks/");
    const framework_path = b.graph.cwdRelativePath(if (target_target == .macos)
        build_options.sdk orelse b.pathJoin(
            &.{ std.mem.trim(u8, b.run(&.{ "xcrun", "--sdk", "macosx", "--show-sdk-path" }), "\n \t"), "/System/Library/Frameworks/" },
        )
    else
        "");

    if (target.result.abi == .msvc) {
        defineForMSVC(deshader_module, target.result);
    }
    switch (target_target) {
        .macos => {
            deshader_module.linkFramework("CoreFoundation", .{});
            deshader_module.linkFramework("Cocoa", .{});
            deshader_module.linkFramework("Security", .{});
            deshader_module.linkFramework("OpenGL", .{});
        },
        .windows => {
            deshader_module.linkSystemLibrary("crypt32", .{});
        },
        else => {},
    }

    if (!build_options.lib_assert) {
        deshader_module.addCMacro("NDEBUG", "");
    }
    // translate zig flags to cflags and cxxflags (will be used when building VCPKG dependencies)
    // uses heap alloctor, because if b.allocator was used, the env would be deallocated after the config phase
    var env = try std.process.Environ.Map.clone(&b.graph.environ_map, b.allocator);
    defer env.deinit();

    inline for (.{ "CFLAGS", "CXXFLAGS" }) |flags| {
        const old = env.get(flags);
        const new_flags = try std.mem.concat(b.allocator, u8, &.{
            if (old) |o| o else "",
            if (build_options.lib_assert) "" else " -DNDEBUG",
            if (build_options.strip) "" else " -g",
            if ((build_options.unwind != null and build_options.unwind != .none) or target.result.os.tag == .windows)
                " -funwind-tables"
            else
                " -fno-unwind-tables",
            if (build_options.stack_check) " -fstack-check" else " -fno-stack-check",
            if (build_options.stack_protector) " -fstack-protector" else " -fno-stack-protector",
        });
        defer b.allocator.free(new_flags);
        try env.put(flags, new_flags);
    }
    if (build_options.sdk) |sdk| {
        try env.put("MACOSSDK", sdk);
    }
    const target_triplet = try std.mem.join(
        b.allocator,
        "-",
        &.{ @tagName(target.result.cpu.arch), @tagName(target_target), @tagName(target.result.abi) },
    );
    try env.put("ZIG_LIB_LINKAGE", @tagName(build_options.lib_linkage));
    try env.put("ZIG_PATH", b.graph.zig_exe);
    try env.put("ZIG_OPTIMIZE", if (build_options.lib_debug) "debug" else "release");
    try env.put("ZIG_TARGET", target_triplet);
    try env.put("ZIG_ARCH", arch.archToVcpkg(target.result.cpu.arch));
    try env.put("ZIG_OSX_ARCH", arch.archToOSXArch(target.result.cpu.arch));
    try env.put("ZIG_OS", switch (target_target) {
        .windows => "Windows",
        .macos => "Darwin",
        .linux => "Linux",
        else => try uppercaseFirstLetter(b.allocator, @tagName(target_target)),
    });

    dependencies_step = try Dependencies.init(b, "dependencies", target.result, env);
    if (build_options.dependencies) try dependencies_step.vcpkg(build_options.triplet);

    deshader_module.addIncludePath(b.path("src/declarations"));
    if (build_options.include) |includeDir| {
        deshader_module.addIncludePath(b.path(includeDir));
    }
    if (build_options.lib_dir) |libDir| {
        deshader_module.addLibraryPath(b.path(libDir));
    }

    // Args parser
    const args_mod = b.addModule("args", .{
        .root_source_file = b.path("libs/positron/vendor/args/args.zig"),
    });
    deshader_module.addImport("args", args_mod);

    // C imports are provided by translate-c
    const translate_c = b.dependency("translate_c", .{});
    const Translator = @import("translate_c").Translator;
    const c_sys = Translator.init(translate_c, .{
        .name = "c_sys",
        .c_source_file = b.path("src/c/sys.h"),
        .target = target,
        .optimize = optimize,
    });
    deshader_module.addImport("c_sys", c_sys.mod);

    const c_commands = Translator.init(translate_c, .{
        .name = "c_commands",
        .c_source_file = b.path("src/c/commands_stub.h"),
        .target = target,
        .optimize = optimize,
    });
    c_commands.addIncludePath(b.path("src/declarations"));
    deshader_module.addImport("c_commands", c_commands.mod);

    const deshader_dependent_dlls: std.ArrayList(String) = .empty;

    // Websocket
    const websocket_dependency = b.dependency("websocket", .{ .target = target, .optimize = optimize });
    const websocket = websocket_dependency.module("websocket");
    deshader_module.addImport("websocket", websocket);

    // OpenGL
    const zigglgen = @import("zigglgen");
    const string_exts = b.option([]const String, "glExtensions", "OpenGL extensions included in the bindings") orelse &[_]String{
        "ARB_shading_language_include",
        "ARB_compute_variable_group_size",
    };
    const exts = try b.allocator.alloc(zigglgen.GeneratorOptions.Extension, string_exts.len);
    for (string_exts, exts) |s, *e| {
        e.* = std.meta.stringToEnum(zigglgen.GeneratorOptions.Extension, s) orelse @panic("Invalid extension");
    }
    defer b.allocator.free(exts);
    const gl_bindings = zigglgen.generateModule(b, .{
        .api = .gl,
        .version = b.option(zigglgen.GeneratorOptions.Version, "glVersion", "OpenGL version to generate bindings for") orelse .@"4.6",
        .profile = b.option(zigglgen.GeneratorOptions.Profile, "glProfile", "OpenGL profile to generate bindings for") orelse .core,
        .extensions = exts,
    });
    deshader_module.addImport("gl", gl_bindings);

    // GLSL Analyzer
    const compressed_spec = b.addModule("glsl_spec.json.zlib", .{
        .root_source_file = compress.addCompressedFile(b, b.path("libs/glsl_analyzer/spec/spec.json")).output,
    });
    const glsl_analyzer_options = b.addOptions();
    glsl_analyzer_options.addOption(bool, "has_websocket", true);
    glsl_analyzer_options.addOption(bool, "vectorized", true);
    glsl_analyzer_options.addOption(bool, "allow_utf8_strings", true);
    const glsl_analyzer = b.addModule("glsl_analyzer", .{
        .root_source_file = b.path("libs/glsl_analyzer.zig"),
        .imports = &[_]std.Build.Module.Import{ .{
            .name = "glsl_spec.json.zlib",
            .module = compressed_spec,
        }, .{
            .name = "websocket",
            .module = websocket,
        }, .{
            .name = "build_options",
            .module = glsl_analyzer_options.createModule(),
        } },
    });
    deshader_module.addImport("glsl_analyzer", glsl_analyzer); // TODO externalize glsl_analyzer

    // Deshader internal library options
    const deshader_options = b.addOptions();
    const option_gl_additional_loader = b.option(String, "glAddLoader", "Name of additional exposed function which will call GL function loader");
    const option_vk_add_instance_loader = b.option(
        String,
        "vkAddInstanceLoader",
        "Name of additional exposed function which will call Vulkan instance function loader",
    );
    const option_vk_add_device_loader = b.option(
        String,
        "vkAddDeviceLoader",
        "Name of additional exposed function which will call Vulkan device function loader",
    );
    deshader_options.addOption(?String, "glAddLoader", option_gl_additional_loader);
    deshader_options.addOption(?String, "vkAddDeviceLoader", option_vk_add_device_loader);
    deshader_options.addOption(?String, "vkAddInstanceLoader", option_vk_add_instance_loader);
    deshader_options.addOption(bool, "logInterception", build_options.log_intercept);
    deshader_options.addOption(String, "deshaderLibName", deshader_lib_name);
    deshader_options.addOption(Options.Level, "log_level", build_options.log_level);
    deshader_options.addOption(Options.OutputType, "otype", build_options.output);
    deshader_options.addOption(?u32, "memory_safety", build_options.memory_safety);
    const version = resolve: {
        const version_result = try std.process.run(
            b.allocator,
            b.graph.io,
            .{ .argv = &.{ "git", "describe", "--tags", "--always", "--abbrev=0", "--exact-match" } },
        );
        if (version_result.term == .exited and version_result.term.exited == 0 and std.ascii.isDigit(version_result.stdout[0])) {
            break :resolve version_result.stdout; // tag with a digit => version number
        } else {
            const rev_result = try std.process.run(b.allocator, b.graph.io, .{ .argv = &.{ "git", "rev-parse", "--short", "HEAD" } });
            if (rev_result.term == .exited and rev_result.term.exited == 0) {
                break :resolve rev_result.stdout; // else use commit hash
            } else {
                break :resolve "unknown";
            }
        }
    };
    deshader_options.addOption([:0]const u8, "version", try b.allocator.dupeSentinel(u8, std.mem.trim(u8, version, " \n\t"), 0));
    const options_module = deshader_options.createModule();
    deshader_module.addImport("options", options_module);

    // Common
    const common = b.addModule("common", .{
        .optimize = optimize,
        .target = target,
        .root_source_file = b.path("src/common.zig"),
        .imports = &.{
            .{ .name = "options", .module = options_module },
            .{ .name = "glsl_analyzer", .module = glsl_analyzer },
            .{ .name = "c_sys", .module = c_sys.mod },
        },
    });
    common.addCMacro("_GNU_SOURCE", ""); // To access dl_iterate_phdr
    if (target.result.abi == .msvc) {
        defineForMSVC(common, target.result);
    }
    deshader_module.addImport("common", common);

    // Symbol Enumeration
    const use_darling = b.systemIntegrationOption("darling", .{});
    const use_wine = b.systemIntegrationOption("wine", .{});
    // Running the prebuilt dumpbin.exe through wine explicitly instead of relying on
    // binfmt_misc: that does not work inside unprivileged containers (e.g. act) and
    // conflicts with mono's MZ registration on some hosts.
    const wine_dumpbin = target_target == .windows and builtin.os.tag != .windows;
    // OpenGL is not directly available in the form of dynamic library on macOS >= 11.x
    const run_symbol_enum_cmd: ?*std.Build.Step.Run = if (!has_dylib_cache) configure: {
        const run_symbol_enum = b.addSystemCommand(switch (target_target) {
            .windows => if (wine_dumpbin)
                &.{ "wine", "bootstrap/tools/dumpbin.exe", "/exports" }
            else
                &.{
                    "bootstrap/tools/dumpbin.exe",
                    "/exports",
                },
            .macos => if (use_darling)
                &.{ "darling", "shell", "nm", "--format=posix", "--defined-only", "-ap" }
            else
                &.{ "nm", "--format=posix", "--defined-only", "-ap" },
            else => &.{ "nm", "--format=posix", "--defined-only", "-DAp" },
        });
        if (use_wine) {
            _ = try std.process.run(b.allocator, b.graph.io, .{ .argv = &.{ "wineserver", "-k" } }); // To apply the new WINEDEBUG settings
        }
        if (use_wine or wine_dumpbin) {
            run_symbol_enum.setEnvironmentVariable("WINEDEBUG", "-all"); //otherwise expectStdErrEqual("") will not ignore fixme messages
        }
        for (gl_lib_names) |libName| {
            if (try positron_sdk.fileWithPrefixExists(b.allocator, b.graph.io, host_libs_location, libName)) |real_name| {
                run_symbol_enum.addArg(try hostToTargetPath(b.allocator, b.graph.io, target_target, .{
                    .path = real_name,
                    .target_sysroot_in_host = host_libs_location,
                }));
            } else {
                if (build_options.ignore_missing) {
                    log.warn("Missing library {s}", .{libName});
                } else {
                    log.err("Missing library {s}", .{libName});
                    std.process.fatal("Missing library {s}", .{libName});
                }
            }
        }
        if (!use_darling) {
            if (try positron_sdk.fileWithPrefixExists(b.allocator, b.graph.io, host_libs_location, vulkan_lib_name)) |real_name| {
                run_symbol_enum.addArg(try hostToTargetPath(b.allocator, b.graph.io, target_target, .{
                    .path = real_name,
                    .target_sysroot_in_host = host_libs_location,
                }));
            } else {
                if (build_options.ignore_missing) {
                    log.warn("Missing library {s}", .{vulkan_lib_name});
                } else {
                    log.err("Missing library {s}", .{vulkan_lib_name});
                    std.process.fatal("Missing library {s}", .{vulkan_lib_name});
                }
            }
        }

        run_symbol_enum.expectExitCode(0);
        if (!use_wine) { // wine can add weird fixme messages, or "fsync: up and running" to the stderr
            run_symbol_enum.expectStdErrEqual("");
        }
        break :configure run_symbol_enum;
    } else null;
    var all_libraries = std.ArrayList([]const u8).empty;
    try all_libraries.appendSlice(b.allocator, gl_lib_names);
    try all_libraries.append(b.allocator, vulkan_lib_name);
    if (build_options.custom_library != null) {
        if (run_symbol_enum_cmd) |cmd| {
            cmd.addArgs(build_options.custom_library.?);
        }
        try all_libraries.appendSlice(b.allocator, build_options.custom_library.?);
    }
    // Parse symbol enumerator output
    const gl_procs = list_gl_procs.addListGlProcs(b, if (builtin.target.os.tag == .macos)
        b.path("libs/mac-fallback.txt")
    else
        run_symbol_enum_cmd.?.captureStdOut(.{}), target_target, .{
        .lib_names = all_libraries.items,
        .symbol_prefixes = gl_symbol_prefixes,
    });
    const transitive_exports = b.createModule(.{ .root_source_file = gl_procs });
    deshader_module.addImport("transitive_exports", transitive_exports);

    //
    // Steps for building generated and embedded files
    //
    const stub_gen_cmd = b.step("generate_stubs", "Generate .zig file with function stubs for deshader library");
    const header_gen_cmd = b.step("generate_headers", "Generate C header file for deshader library");

    const short_stubs_run = try generate_stubs.addGenerateStubs(b, true);
    stub_gen_cmd.dependOn(&short_stubs_run.step);
    const deshader_stubs = b.createModule(.{
        .root_source_file = short_stubs_run.captureStdOut(.{ .basename = "deshader.zig" }),
    });

    {
        //
        // Other components / dependencies
        // NOTE: must be run manually with `zig build dependencies` before `zig  build`
        //

        // Prepare the toolchain
        // Create a script that acts as `ar` script. Redirects commands to `zig ar``
        const ar_name = if (builtin.target.os.tag == .windows) ".build/ar.bat" else ".build/ar";
        b.root.access(b.graph.io, ar_name, .{}) catch {
            if (std.Io.Dir.path.dirname(ar_name)) |dir| try b.root.createDirPath(b.graph.io, dir);
            const file = try b.root.root_dir.handle.createFile(b.graph.io, ar_name, .{});
            defer file.close(b.graph.io);
            try file.writeStreamingAll(
                b.graph.io,
                if (builtin.target.os.tag == .windows)
                    "\"%ZIG_PATH%\" ar %*"
                else
                    "#!/bin/sh\n \"$ZIG_PATH\" ar $@",
            );
        };
        // Set execution permissions
        if (builtin.target.os.tag != .windows) {
            const full_path = try b.root.joinStringZ(b.allocator, ar_name);
            const f = try std.Io.Dir.cwd().openFile(b.graph.io, full_path, .{});
            defer f.close(b.graph.io);
            const stat = try f.stat(b.graph.io);
            try f.setPermissions(b.graph.io, @fromBackingInt(@backingInt(stat.permissions) | 0o111));
        }

        // Build dependencies
        b.top_level_steps.get("install").?.description = "Download dependencies managed by Zig";

        const editor_cmd = b.step("editor", "Bootstrap building internal Deshader components and dependencies");
        editor_cmd.dependOn(dependencies_step.step);
        const vcpkg_cmd = b.step("vcpkg", "Download and build dependencies managed by vcpkg");
        vcpkg_cmd.dependOn(dependencies_step.step);

        //
        // Emit .zig file with function stubs
        //
        {
            const short_stubs = short_stubs_run.captureStdOut(.{ .basename = "deshader.zig" });
            const short_stubs_install = b.addInstallHeaderFile(short_stubs, "deshader/deshader.zig");
            short_stubs_install.step.dependOn(&short_stubs_run.step);
            // automatically create zig stubs when building the library
            deshader_lib_cmd.dependOn(&short_stubs_install.step);
        }

        //
        // Emit H File and short zig stubs
        //
        {
            // no-short stubs for the C header
            const long_stubs_run = try generate_stubs.addGenerateStubs(b, false);
            const long_stubs = long_stubs_run.captureStdOut(.{ .basename = "deshader_prefixed.zig" });
            const long_stubs_install = b.addInstallHeaderFile(long_stubs, "deshader/deshader_prefixed.zig");
            long_stubs_install.step.dependOn(&long_stubs_run.step);

            var header_gen = b.addExecutable(.{
                .name = "generate_headers",
                .root_module = b.createModule(.{
                    .optimize = optimize,
                    .root_source_file = b.path("bootstrap/generate_headers.zig"),
                    .target = b.resolveTargetQuery(std.Target.Query{}),
                    .strip = true,
                }),
            });
            const heade_gen_opts = b.addOptions();
            // h_dir is a generated output directory (created at install time), so it
            // cannot be tracked as an existing input directory (addOptionPathDirectory
            // fails on a clean tree because the directory does not exist yet).
            heade_gen_opts.addOptionPathUntracked("h_dir", .{ .relative = .{ .base = .install_include, .sub_path = "deshader" } });
            heade_gen_opts.addOptionPath("typesPath", b.path("src/declarations/types.zig"));
            heade_gen_opts.addOptionPath("instrumentationPath", b.path("src/declarations/instrumentation.zig"));
            heade_gen_opts.addOptionPath("shadersPath", b.path("src/declarations/shaders.zig"));
            header_gen.root_module.addOptions("options", heade_gen_opts);
            header_gen.root_module.addAnonymousImport("header_gen", .{
                .root_source_file = b.path("libs/zig-header-gen/src/header_gen.zig"),
            });

            header_gen.step.dependOn(&long_stubs_run.step);
            header_gen.root_module.addAnonymousImport("deshader_stubs", .{ .root_source_file = long_stubs });

            header_gen_cmd.dependOn(&header_gen.step);
            const header_run = b.addRunArtifact(header_gen);
            header_run.step.dependOn(&b.addInstallHeaderFile(b.path("src/declarations/macros.h"), "deshader/macros.h").step);
            header_run.step.dependOn(&b.addInstallHeaderFile(b.path("src/declarations/commands.h"), "deshader/commands.h").step);
            // automatically create header when building the library
            deshader_lib_cmd.dependOn(&header_run.step);
            header_gen_cmd.dependOn(&header_run.step);
        }
    }

    //
    // Docs
    //
    const docs_path = deshader_lib.getEmittedDocs();
    const docs_install = b.addInstallDirectory(.{
        .source_dir = docs_path,
        .install_dir = .{ .custom = "docs" },
        .install_subdir = "",
    });
    const deshader_docs = b.step("docs", "Generate API documentation");
    const replaced_index = replace_icon.addReplaceIcon(b, .{ .docs = docs_path, .icon_svg = b.path("guide/icon-wide.svg") });
    const replaced_copy = b.addInstallFileWithDir(
        replaced_index,
        .{ .custom = "docs" },
        "index.html",
    );
    replaced_copy.step.dependOn(&docs_install.step);
    deshader_docs.dependOn(&replaced_copy.step);

    //
    // Launcher utility
    //
    const launcher_exe = b.addExecutable(.{
        .name = "deshader-run",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/launcher/launcher.zig"),
            .link_libc = true,
            .optimize = optimize,
            .target = target,
        }),
        .linkage = build_options.linkage,
    });
    launcher_exe.use_llvm = build_options.llvm;
    launcher_exe.root_module.error_tracing = build_options.traces;
    launcher_exe.root_module.strip = build_options.strip;
    launcher_exe.root_module.unwind_tables = build_options.unwind;
    launcher_exe.root_module.sanitize_c = build_options.sanitize;
    launcher_exe.root_module.stack_check = build_options.stack_check;
    launcher_exe.root_module.stack_protector = build_options.stack_protector;
    launcher_exe.root_module.valgrind = build_options.valgrind;
    launcher_exe.each_lib_rpath = false;
    launcher_exe.root_module.addImport("common", common);

    launcher_exe.root_module.addImport("args", args_mod);
    launcher_exe.root_module.addImport("glsl_analyzer", glsl_analyzer); // TODO externalize glsl_analyzer

    const launcher_install = b.addInstallArtifact(launcher_exe, .{});
    {
        const launcher_cmd = b.step("launcher", "Build Deshader Launcher - a utility to run any application with Deshader");
        if (build_options.output == .none) {
            launcher_cmd.dependOn(&launcher_exe.step);
        } else {
            launcher_cmd.dependOn(&launcher_install.step);
        }
    }

    const launcher_options = b.addOptions();
    launcher_options.addOption(String, "deshaderLibName", deshader_lib_name);
    launcher_options.addOption(?u32, "memory_safety", build_options.memory_safety);
    launcher_options.addOption(String, "deshaderRelativeRoot", if (target_target == .windows) "." else "../lib");

    // Editor
    {
        const editor_directory = "editor";
        const editor_dir_absolute = try b.root.joinString(b.allocator, editor_directory);
        if (build_options.editor) {
            launcher_exe.step.dependOn(dependencies_step.step);
        }

        var files = std.ArrayList(String).empty;
        defer files.deinit(b.allocator);

        // Add all file names in the editor dist folder to `files`
        if (build_options.editor) {
            const editor_files = try b.root.root_dir.handle.readFileAlloc(
                b.graph.io,
                editor_directory ++ "/required.txt",
                b.allocator,
                .limited(1024 * 1024),
            );
            var editor_files_lines = std.mem.splitScalar(u8, editor_files, '\n');
            editor_files_lines.reset();
            while (editor_files_lines.next()) |line| {
                const path = try b.allocator.print("{s}/{s}", .{ editor_directory, std.mem.trim(u8, line, "\n\r\t ") });
                try files.append(b.allocator, path);
                if (optimize != .debug) {
                    // In debug mode files are served from physical filesystem so one does not need to recompile Deshader each time
                    try embedCompressedFile(launcher_exe, if (build_options.editor) dependencies_step.step else null, path);
                }
            }
        }

        // Add the file names as an option to the exe, making it available
        // as a string array at comptime in main.zig
        launcher_options.addOption([]const String, "files", files.items);
        launcher_options.addOption(String, "editor_dir", editor_directory);
        launcher_options.addOption(String, "editor_dir_absolute", editor_dir_absolute);
        launcher_options.addOption(bool, "editor", build_options.editor);
    }
    launcher_exe.root_module.addOptions("options", launcher_options);
    launcher_exe.root_module.addCMacro("_GNU_SOURCE", ""); // To access dlinfo
    if (target_target == .windows) {
        launcher_exe.root_module.addWin32ResourceFile(.{ .file = b.path(b.pathJoin(&.{ "src", "resources.rc" })) });
    }

    //
    // Zig and VCPKG libraries - must be at the end of configure phase, for the DependenciesStep to be correctly populated
    //
    var glslang_dependency: ?*std.Build.Dependency = null;
    {
        // Dependent DLLLs must be added to options after the list is populated
        launcher_options.addOption([]const String, "dependencies", deshader_dependent_dlls.items);
        if (target_target == .windows) {
            deshader_options.addOption([]const String, "dependencies", deshader_dependent_dlls.items);
        }

        // Native File Dialog
        const nfd_dependency = b.dependency("nativefiledialog_extended", .{
            .target = target,
            .optimize = optimize,
            .pie = build_options.linkage == .dynamic,
            .linkage = .static,
            .strip = build_options.strip,
        });
        const nfd = nfd_dependency.artifact("nfd");

        if (build_options.force_host_libs) {
            var arena = std.heap.ArenaAllocator.init(b.allocator);
            defer arena.deinit();

            const native_target = builtin.target;
            const n_paths = try std.zig.system.NativePaths.detect(arena.allocator(), b.graph.io, &native_target, &b.graph.environ_map);
            for (n_paths.lib_dirs.items) |lib_dir| if (pathExists(b.graph.io, lib_dir)) |_| {
                nfd.root_module.addLibraryPath(b.graph.cwdRelativePath(lib_dir));
                launcher_exe.root_module.addLibraryPath(b.graph.cwdRelativePath(lib_dir));
            };
            for (n_paths.include_dirs.items) |include_dir| {
                nfd.root_module.addSystemIncludePath(b.graph.cwdRelativePath(include_dir));
                launcher_exe.root_module.addSystemIncludePath(b.graph.cwdRelativePath(include_dir));
            }
        }

        launcher_exe.root_module.linkLibrary(nfd);
        if (target_target == .linux) {
            launcher_exe.root_module.linkSystemLibrary("gtk+-3.0", .{});
        }

        const c_launcher = Translator.init(translate_c, .{
            .name = "c_launcher",
            .c_source_file = b.path("src/c/launcher.h"),
            .target = target,
            .optimize = optimize,
            .link_system_libs = if (target_target == .linux) &.{.{ .name = "gtk+-3.0" }} else &.{},
        });
        c_launcher.linkLibrary(nfd);
        launcher_exe.root_module.addImport("c_launcher", c_launcher.mod);

        // GLSLang
        if (build_options.system_glslang) {
            inline for (.{ "glslang", "glslang-default-resource-limits", "MachineIndependent", "GenericCodeGen" }) |l| {
                const lib_name = if (target_target == .windows) if (b.graph.release_mode == .off) l ++ "d" else l else l;
                build_options.system_glslang = build_options.system_glslang and try positron_sdk.systemHasLib(
                    deshader_module,
                    &.{host_libs_location},
                    lib_name,
                );

                if (build_options.system_glslang) {
                    deshader_module.linkSystemLibrary(lib_name, .{ .preferred_link_mode = .dynamic });
                }
            }
        }
        if (!build_options.system_glslang) {
            glslang_dependency = b.dependency("glslang", .{
                .target = target,
                .optimize = optimize,
            });
            deshader_module.linkLibrary(glslang_dependency.?.artifact("glslang"));
        }

        const c_glslang = Translator.init(translate_c, .{
            .name = "c_glslang",
            .c_source_file = b.path("src/c/glslang.h"),
            .target = target,
            .optimize = optimize,
        });
        if (glslang_dependency) |dep| c_glslang.linkLibrary(dep.artifact("glslang"));
        deshader_module.addImport("c_glslang", c_glslang.mod);

        // GLFW
        build_options.system_glfw = build_options.system_glfw and try positron_sdk.systemHasLib(deshader_module, &.{host_libs_location}, "glfw3");
    }

    if (build_options.editor) {
        if (build_options.dependencies) try dependencies_step.editor(); //TODO do not always do everything
        launcher_exe.root_module.link_libcpp = true;
    }

    // HTTP
    const httpz_dependency = b.dependency("httpz", .{ .target = target, .optimize = optimize });
    const httpz = httpz_dependency.module("httpz");

    // Positron SDK
    const positron_wv_dep = b.dependencyFromBuildZig(positron_sdk, .{
        .target = target,
        .optimize = optimize,
        .libs = @as([]const String, &.{host_libs_location}),
        .static = build_options.linkage == .static,
    });
    const positron_no_wv_dep = b.dependencyFromBuildZig(positron_sdk, .{
        .target = target,
        .optimize = optimize,
        .libs = @as([]const String, &.{host_libs_location}),
        .static = build_options.linkage == .static,
        .link_webview = false,
    });
    const positron_wv = positron_wv_dep.module("positron");
    const positron_no_wv = positron_no_wv_dep.module("positron");
    deshader_module.addImport("positron", positron_no_wv);
    deshader_module.addImport("httpz", httpz);
    launcher_exe.root_module.addImport("positron", positron_wv);
    launcher_exe.root_module.addImport("httpz", httpz);
    launcher_exe.step.dependOn(dependencies_step.step);

    try setOutputFormat(deshader_lib, deshader_lib_cmd);
    if (build_options.output != .none) {
        const deshader_install = b.addInstallArtifact(deshader_lib, .{});
        deshader_lib_cmd.dependOn(&deshader_install.step);
    }

    if (target_target == .windows) {
        const icon = b.addInstallBinFile(b.path("src/deshader.ico"), "deshader.ico");
        deshader_lib.step.dependOn(&icon.step);
        deshader_lib.root_module.addWin32ResourceFile(.{ .file = b.path(b.pathJoin(&.{ "src", "resources.rc" })) });
    }

    //
    // Example usages demonstration applications
    //
    {
        const examples_cmd = b.step("examples", "Example OpenGL apps");

        const example_bootstraper = b.addExecutable(.{
            .name = "deshader-examples-all",
            .root_module = b.createModule(.{
                .root_source_file = b.path("examples/examples.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        const sub_examples = struct {
            const quad = "quad";
            const sdf = "sdf";
            const linked = "linked";
            const quad_cpp = "quad_cpp";
            const debug_commands = "debug_commands";
            const linked_cpp = "linked_cpp";
        };
        const example_options = b.addOptions();
        example_options.addOption(
            []const String,
            "exampleNames",
            &.{ sub_examples.quad, sub_examples.linked, sub_examples.linked_cpp, sub_examples.debug_commands, sub_examples.quad_cpp },
        );
        example_bootstraper.use_llvm = build_options.llvm;
        example_bootstraper.root_module.addOptions("options", example_options);
        example_bootstraper.step.dependOn(header_gen_cmd);

        // Various example applications
        {
            // Raw GLFW C API for the examples
            const glfw_sys_dep = b.dependency("glfw", .{ .target = target, .optimize = optimize });
            const c_glfw = Translator.init(translate_c, .{
                .name = "c_glfw",
                .c_source_file = b.path("src/c/glfw.h"),
                .target = target,
                .optimize = optimize,
            });
            c_glfw.linkLibrary(glfw_sys_dep.artifact("glfw"));

            const example_modules = .{
                .{ .name = "gl", .module = gl_bindings },
                .{ .name = "deshader", .module = deshader_stubs },
                .{ .name = "c_glfw", .module = c_glfw.mod },
            };

            // Use zig-glfw
            const zig_glfw_dep = b.dependency("zig_glfw", .{
                .target = target,
                .optimize = optimize,
            });

            // Full screen quad with GLFW
            const glfw_module = zig_glfw_dep.module("zig-glfw");

            const example_quad = try createSubExample(
                example_bootstraper,
                sub_examples.quad,
                "examples/" ++ sub_examples.quad ++ ".zig",
                example_modules ++ .{.{ .name = "zig_glfw", .module = glfw_module }},
            );
            try addVcpkgInstalledPaths(b, glfw_module, build_options.triplet, build_options.lib_debug);
            example_quad.root_module.link_libc = true;

            const example_sdf = try createSubExample(
                example_bootstraper,
                sub_examples.sdf,
                "examples/" ++ sub_examples.sdf ++ ".zig",
                example_modules ++ .{.{ .name = "zig_glfw", .module = glfw_module }},
            );
            example_sdf.root_module.link_libc = true;

            // Deshader Linked to an executable
            const example_linked = try createSubExample(
                example_bootstraper,
                sub_examples.linked,
                "examples/" ++ sub_examples.linked ++ ".zig",
                example_modules,
            );
            if (build_options.output != .none) example_linked.root_module.linkLibrary(deshader_lib);

            // Quad in C++
            const example_quad_cpp = try createSubExample(
                example_bootstraper,
                sub_examples.quad_cpp,
                "examples/" ++ sub_examples.quad ++ ".cpp",
                .{},
            );
            example_quad_cpp.root_module.addIncludePath(.{ .relative = .{ .base = .install_include } });
            example_quad_cpp.root_module.link_libcpp = true;
            try linkGlew(example_quad_cpp, build_options.triplet, .{
                .prefer_system = build_options.system_glew,
                .debug_lib = build_options.lib_debug,
            });

            // Embed shaders into the executable
            if (target_target == .windows) {
                glfw_module.linkSystemLibrary("gdi32", .{});
                example_quad_cpp.root_module.addWin32ResourceFile(.{ .file = b.path(b.pathJoin(&.{ "examples", "shaders.rc" })) });
                example_quad_cpp.root_module.addCMacro("WIN32", "");
            } else {
                example_quad_cpp.root_module.addCMacro("_LIBCPP_HAS_NO_WIDE_CHARACTERS", "");
                inline for (.{ "fragment.frag", "vertex.vert" }) |shader| {
                    if (builtin.target.os.tag == .macos) { // TODO do not run on every configure
                        // https://stackoverflow.com/questions/8923097/compile-a-binary-file-for-linking-osx
                        const gcc = b.addSystemCommand(&.{ "gcc", "-c", "../bootstrap/stub.c" });
                        gcc.setCwd(b.path("examples"));
                        const stub = gcc.addOutputFileArg("stub.o");
                        const ld = b.addSystemCommand(&.{ "ld", "-r" });
                        ld.setCwd(b.path("examples"));
                        ld.addArg("-sectcreate");
                        ld.addArg("binary");
                        ld.addArg(shader);
                        ld.addArg(shader);
                        ld.addFileArg(stub);
                        example_quad_cpp.root_module.addObjectFile(ld.addOutputFileArg(shader ++ ".o"));
                    } else {
                        const ld = b.addSystemCommand(&.{ "ld", "--relocatable", "--format", "binary" });
                        ld.setCwd(b.path("examples"));
                        ld.addArg("--output");
                        const output = ld.addOutputFileArg(shader ++ ".o");
                        ld.addArg(shader);
                        example_quad_cpp.root_module.addObjectFile(output);
                    }
                }
            }

            // Linking Deshader with C++ code
            const example_linked_cpp = try createSubExample(example_bootstraper, sub_examples.linked_cpp, "examples/linked.cpp", .{});
            example_linked_cpp.root_module.addIncludePath(.{ .relative = .{ .base = .install_include } });
            if (build_options.output != .none) {
                example_linked_cpp.root_module.linkSystemLibrary("deshader", .{});
                example_linked_cpp.root_module.addLibraryPath(.{ .relative = .{ .base = .install_lib } }); //implib or .so
                example_linked_cpp.step.dependOn(deshader_lib_cmd);
            }
            if (target_target == .windows) {
                example_linked_cpp.root_module.addLibraryPath(.{ .relative = .{ .base = .install_bin } }); // .dll is in bin folder
            } else {
                example_linked_cpp.root_module.addCMacro("_LIBCPP_HAS_NO_WIDE_CHARACTERS", "");
            }
            example_linked_cpp.each_lib_rpath = false;
            example_linked_cpp.root_module.link_libcpp = true;

            // Using unobtrusive Deshader Library commands
            const example_debug_commands = try createSubExample(example_bootstraper, sub_examples.debug_commands, "examples/debug_commands.cpp", .{});
            example_debug_commands.root_module.addIncludePath(.{ .relative = .{ .base = .install_include } });
            if (target_target != .windows) {
                example_debug_commands.root_module.addCMacro("_LIBCPP_HAS_NO_WIDE_CHARACTERS", "");
            }
            example_debug_commands.root_module.link_libcpp = true;
            example_debug_commands.root_module.addFrameworkPath(framework_path);
            example_debug_commands.root_module.addFrameworkPath(system_framwork_path);
            try linkGlew(example_debug_commands, build_options.triplet, .{
                .prefer_system = build_options.system_glew,
                .debug_lib = build_options.lib_debug,
            });

            const system_libs_available = build_options.system_glfw;
            if (system_libs_available) {
                log.info("All required libraries are supplied by system, skipping installing vcpkg dependencies", .{});
            }

            inline for (.{ example_quad, example_sdf, example_quad_cpp, example_debug_commands }) |example| {
                if (build_options.system_glfw)
                    example.root_module.linkSystemLibrary("glfw3", .{})
                else {
                    example.step.dependOn(dependencies_step.step);
                    try linkVcpkgLibrary(example, build_options.lib_debug, .{ .name = "glfw3", .triplet = build_options.triplet });
                    _ = try installVcpkgLibrary(b, .bin, target_target, build_options.lib_debug, .{
                        .name = "glfw3",
                        .triplet = build_options.triplet,
                    });
                }

                if (!system_libs_available) {
                    try addVcpkgInstalledPaths(b, example, build_options.triplet, build_options.lib_debug);
                }

                switch (target_target) {
                    .linux => example.root_module.linkSystemLibrary("x11", .{}),
                    .macos => {
                        example.root_module.linkFramework("Cocoa", .{});
                        example.root_module.linkFramework("OpenGL", .{});
                        example.root_module.linkFramework("IOKit", .{});
                        example.root_module.linkFramework("QuartzCore", .{});
                        example.root_module.addFrameworkPath(framework_path);
                        example.root_module.addFrameworkPath(system_framwork_path);
                    },
                    else => {},
                }
            }
        }
        examples_cmd.dependOn(stub_gen_cmd);

        // Run examples by `deshader-run`
        const examples_run = b.addRunArtifact(launcher_install.artifact);
        const examples_run_cmd = b.step("examples-run", "Run example with injected Deshader debugging");
        examples_run.setEnvironmentVariable("DESHADER_LIB", try std.Io.Dir.path.join(b.allocator, &.{ if (target_target == .windows)
            "."
        else
            "../../lib", deshader_lib_name }));
        examples_run.setCwd(.{ .relative = .{ .base = .install_bin, .sub_path = "deshader-examples" } });
        examples_run.setEnvironmentVariable("DESHADER_PROCESS", "quad:quad_cpp:editor:debug_commands");
        examples_run.setEnvironmentVariable((if (target_target == .macos) "DYLD_LIBRARY_PATH" else "LD_LIBRARY_PATH"), "../../lib");
        examples_run.addArg("-no-whitelist");
        examples_run.addArtifactArg(example_bootstraper);
        examples_run_cmd.dependOn(&examples_run.step);
        const example_bootstraper_install = b.addInstallArtifact(example_bootstraper, .{});
        if (build_options.output == .none) {
            examples_cmd.dependOn(&example_bootstraper.step);
            examples_run.step.dependOn(&example_bootstraper.step);
        } else {
            examples_cmd.dependOn(&example_bootstraper_install.step);
            examples_run.step.dependOn(&example_bootstraper_install.step);
        }
    }

    //
    // Tests
    //
    // Creates a step for unit testing. This only builds the test executable
    // but does not run it.
    const main_tests = b.addTest(.{
        .root_module = deshader_module,
    });
    main_tests.use_llvm = option_llvm;

    const run_main_tests = b.addRunArtifact(main_tests);

    // This creates a build step. It will be visible in the `zig build --help` menu,
    // and can be selected like this: `zig build test`
    // This will evaluate the `test` step rather than the default, which is "install".
    const test_step = b.step("test", "Run library tests");
    test_step.dependOn(&run_main_tests.step);

    //
    // Linting
    //
    // zlinter is integrated from source into the build; zwanzig runs as a
    // host-optimized executable. `lint` runs both, `lint-zlinter` and
    // `lint-zwanzig` run them individually.
    const lint_zlinter_cmd = b.step("lint-zlinter", "Lint source code with zlinter");
    lint_zlinter_cmd.dependOn(lint_zlinter: {
        // All built-in rules are enabled; categories where the codebase has a
        // consistent convention are enforced as errors, mixed-style categories
        // are downgraded to warnings (zlinter only fails on errors), and
        // pedantic per-directory tweaks live in `zlinter.zon` files.
        var lint_builder = zlinter.builder(b, .{ .optimize = .ReleaseSafe });
        inline for (@typeInfo(zlinter.BuiltinLintRule).@"enum".field_values) |rule_value| {
            const rule: zlinter.BuiltinLintRule = @fromBackingInt(@intCast(rule_value));
            lint_builder.addRule(.{ .builtin = rule }, switch (rule) {
                // Project style: struct fields snake_case except DAP/GL mirror
                // structs (debug.zig, gl.zig) which keep their wire format ->
                // warnings. Enum fields are domain-dependent (TitleCase for
                // internal enums, wire names like `gl_vertex`/`request` for
                // GL/DAP mirrors) -> warnings.
                .field_naming => .{
                    .enum_field = .{ .warning = .title_case },
                    .struct_field = .{ .warning = .snake_case },
                    .struct_field_that_is_type = .{ .warning = .snake_case },
                    .union_field = .{ .warning = .snake_case },
                },
                // Project style: constants, locals and factory functions are
                // mixed -> warnings. Namespace declarations are TitleCase when
                // exported (`pub const Log = ...`) but plain imports stay
                // lowercase (`const std = @import("std")`) -> warnings.
                .declaration_naming => .{
                    .decl_that_is_namespace = .{ .warning = .title_case },
                    .const_decl = .{ .warning = .snake_case },
                    .var_decl = .{ .warning = .snake_case },
                    .decl_that_is_type = .{ .warning = .title_case },
                    .decl_that_is_fn = .{ .warning = .camel_case },
                    .decl_that_is_type_fn = .{ .warning = .title_case },
                },
                // Exported C ABI functions follow external naming conventions.
                .function_naming => .{
                    .exclude_export = true,
                    .function = .{ .warning = .camel_case },
                    .function_that_returns_type = .{ .warning = .title_case },
                    .function_arg = .{ .warning = .snake_case },
                    .function_arg_that_is_type = .{ .warning = .title_case },
                    .function_arg_that_is_fn = .{ .warning = .camel_case },
                },
                // The project intentionally keeps module-per-file naming
                // (commands.zig, processor.zig, ...) - see README lint section.
                .file_naming => .{ .file_namespace = .off, .file_struct = .off },
                // Global service state is the established architecture here.
                .no_global_vars => .{ .severity = .warning },
                // Allow unlabeled continue one level deeper than the default.
                .require_labeled_continue => .{ .max_unlabeled_depth = 3 },
                else => .{},
            });
        }
        lint_builder.addPaths(.{
            .include_dirs = &.{ b.path("src"), b.path("examples"), b.path("bootstrap") },
            .include_files = &.{b.path("build.zig")},
            // WORKAROUND: zlinter (0.17.x, commit 13c9aa9) crashes with a
            // stack overflow (infinite recursion in DeclStore.resolveExprDecl/
            // resolveMemberDecl) when resolving the `ShaderDir`/`ProgramDir`
            // fields of `VirtualDir` in this file. Re-enable once fixed upstream.
            .exclude_files = &.{b.path("src/services/frontend.zig")},
        });
        break :lint_zlinter lint_builder.build();
    });

    const lint_zwanzig_cmd = b.step("lint-zwanzig", "Analyze source code with zwanzig");
    const zwanzig_dep = b.dependency("zwanzig", .{ .target = b.graph.host, .optimize = .ReleaseFast });
    const run_zwanzig = b.addRunArtifact(zwanzig_dep.artifact("zwanzig"));
    run_zwanzig.addArgs(&.{ "src", "examples", "bootstrap", "build.zig" });
    run_zwanzig.addPassthruArgs();
    lint_zwanzig_cmd.dependOn(&run_zwanzig.step);

    const lint_cmd = b.step("lint", "Run all linters (zlinter + zwanzig)");
    lint_cmd.dependOn(lint_zlinter_cmd);
    lint_cmd.dependOn(lint_zwanzig_cmd);

    // Clean step
    const clean_step = b.step("clean", "Remove zig-out and zig-cache folders");
    const clean_run = b.addSystemCommand(switch (builtin.target.os.tag) {
        .windows => &[_]String{ "cmd", "/c", "del", "/s", "/q" },
        .linux, .macos => &[_]String{ "rm", "-rf" },
        else => unreachable,
    } ++ &[_]String{ "zig-out", ".zig-cache" });
    clean_run.step.dependOn(b.getUninstallStep());
    clean_step.dependOn(&clean_run.step);
}

fn embedCompressedFile(compile: *std.Build.Step.Compile, depend_on: ?*std.Build.Step, path: String) !void {
    const compressed = compress.addCompressedFile(compile.step.owner, compile.step.owner.path(path));
    if (depend_on) |d| {
        compressed.run.step.dependOn(d);
    }
    compile.root_module.addAnonymousImport(path, .{
        .root_source_file = compressed.output,
    });
    compile.step.dependOn(&compressed.run.step);
}

pub fn createSubExample(compile: *std.Build.Step.Compile, comptime name: String, path: String, modules: anytype) !*std.Build.Step.Compile {
    var step = &compile.step;
    const b = compile.step.owner;
    const is_zig = std.mem.endsWith(u8, path, "zig");
    const sub_target = compile.rootModuleTarget();
    const sub_exe = step.owner.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = if (is_zig) b.path(path) else null,
            .optimize = compile.root_module.optimize orelse .safe,
            .strip = build_options.strip,
            .sanitize_c = build_options.sanitize,
            .stack_check = build_options.stack_check,
            .stack_protector = build_options.stack_protector,
            .target = step.owner.resolveTargetQuery(std.Target.Query.fromTarget(&sub_target)),
            .unwind_tables = build_options.unwind,
            .valgrind = build_options.valgrind,
        }),
    });
    if (is_zig) {
        sub_exe.root_module.error_tracing = build_options.traces;
    }
    sub_exe.use_llvm = build_options.llvm;
    if (!is_zig) {
        sub_exe.root_module.addCSourceFile(.{
            .file = b.path(path),
        });
    }
    var arena = std.heap.ArenaAllocator.init(b.allocator);
    defer arena.deinit();
    const native_target = if (build_options.force_host_libs)
        builtin.target
    else
        compile.rootModuleTarget();
    const n_paths = try std.zig.system.NativePaths.detect(arena.allocator(), b.graph.io, &native_target, &b.graph.environ_map);
    for (n_paths.lib_dirs.items) |lib_dir| if (pathExists(b.graph.io, lib_dir)) |_| {
        sub_exe.root_module.addLibraryPath(b.graph.cwdRelativePath(lib_dir));
    };
    for (n_paths.include_dirs.items) |include_dir| {
        sub_exe.root_module.addSystemIncludePath(b.graph.cwdRelativePath(include_dir));
    }
    inline for (modules) |mod| {
        sub_exe.root_module.addImport(mod.name, mod.module);
    }
    const target = compile.rootModuleTarget().os.tag;

    if (target == .windows) {
        sub_exe.root_module.linkSystemLibrary("opengl32", .{});
    }
    const examples_dirname = "deshader-examples";
    if (build_options.output == .none) {
        step.dependOn(&sub_exe.step);
    } else {
        const sep = std.Io.Dir.path.sep_str;
        const install = step.owner.addInstallArtifact(
            sub_exe,
            .{
                .dest_sub_path = try std.mem.concat(
                    step.owner.allocator,
                    u8,
                    &.{ examples_dirname, sep, name, if (target == .windows) ".exe" else "" },
                ),
                .pdb_dir = if (target == .windows) .{ .override = .{ .custom = b.pathJoin(&.{ "bin", examples_dirname }) } } else .default,
            },
        );
        step.dependOn(&install.step);
    }
    return sub_exe;
}

fn addVcpkgInstalledPaths(b: *std.Build, c: anytype, triplet: String, debug_lib: bool) !void {
    const m = if (@hasField(@TypeOf(c.*), "root_module")) c.root_module else c;
    const debug = if (debug_lib) "debug" else "";
    m.addIncludePath(b.path(b.pathJoin(&.{ ".build", "vcpkg_installed", triplet, "debug", "include" })));
    m.addIncludePath(b.path(b.pathJoin(&.{ ".build", "vcpkg_installed", triplet, "include" })));
    if ((if (@hasDecl(@TypeOf(c.*), "rootModuleTarget")) c.rootModuleTarget() else if (c.resolved_target) |r|
        r.result
    else
        builtin.target).os.tag == .windows)
    {
        m.addLibraryPath(b.path(b.pathJoin(&.{ ".build", "vcpkg_installed", triplet, debug, "bin" })));
    }
    m.addLibraryPath(b.path(b.pathJoin(&.{ ".build", "vcpkg_installed", triplet, debug, "lib" })));
}

/// Must be called at the end of configure phase, because it could dispatch vcpkg installation
fn linkVcpkgLibraryStatus(
    compile: anytype,
    debug: bool,
    options: struct { name: String, triplet: String },
) !bool {
    const name = options.name;
    const triplet = options.triplet;
    const b = if (@hasField(@TypeOf(compile.*), "step")) compile.step.owner else compile.owner;
    const target = if (@hasDecl(@TypeOf(compile.*), "rootModuleTarget")) compile.rootModuleTarget() else if (compile.resolved_target) |r|
        r.result
    else
        builtin.target;
    const m = if (@hasField(@TypeOf(compile.*), "root_module")) compile.root_module else compile;

    const vcpkg_dir = b.pathJoin(&.{ ".build", "vcpkg_installed", triplet, if (debug) "debug" else "" });
    b.root.access(b.graph.io, vcpkg_dir, .{}) catch {
        // VCPKG libraries were not installed previously so all our checks would fail. Try to install them
        // right now so that configuration can proceed; if that is not possible, fall back to system libraries.
        log.debug("Starting VCPKG installation in configuration phase", .{});
        if (!dependencies_step.has_vcpkg) dependencies_step.vcpkg(triplet) catch |err| {
            log.warn("Could not schedule VCPKG installation: {}", .{err});
            return false;
        };
        dependencies_step.runVcpkgNow(triplet) catch |err| {
            log.warn("Could not install VCPKG dependencies in configuration phase: {}", .{err});
            return false;
        };
    };

    const vcpkg_dir_real = try b.root.joinString(b.allocator, vcpkg_dir);
    defer b.allocator.free(vcpkg_dir_real);

    inline for (.{ "lib", "" }) |prefix| {
        // todo can be .a on MinGW
        if (try positron_sdk.fileWithPrefixExists(b.allocator, b.graph.io, vcpkg_dir_real, try std.mem.concat(
            b.allocator,
            u8,
            &.{ "lib", std.Io.Dir.path.sep_str, prefix, name, target.staticLibSuffix() },
        ))) |full_name| {
            m.addObjectFile(b.graph.cwdRelativePath(full_name));
            log.info("Linked {s} from VCPKG", .{full_name});
            return true;
        } else if (try positron_sdk.fileWithPrefixExists(b.allocator, b.graph.io, vcpkg_dir_real, try std.mem.concat(
            b.allocator,
            u8,
            &.{ "bin", std.Io.Dir.path.sep_str, prefix, name, target.staticLibSuffix() },
        ))) |full_name| {
            m.addObjectFile(b.graph.cwdRelativePath(full_name));
            log.info("Linked {s} from VCPKG", .{full_name});
            return true;
        }
    }
    return false;
}

fn linkVcpkgLibrary(compile: anytype, debug: bool, options: struct { name: String, triplet: String }) !void {
    const name = options.name;
    if (!try linkVcpkgLibraryStatus(compile, debug, .{ .name = options.name, .triplet = options.triplet })) {
        if (@hasField(@TypeOf(compile.*), "root_module")) compile.root_module.linkSystemLibrary(name, .{}) else compile.linkSystemLibrary(name, .{});
        log.warn("Could not link {s} from VCPKG but maybe it is in system.", .{name});
    }
}

fn installVcpkgLibrary(
    b: *std.Build,
    install_dir: std.Build.InstallDir,
    os: std.Target.Os.Tag,
    debug_lib: bool,
    options: struct { name: String, triplet: String },
) !String {
    const name = options.name;
    const triplet = options.triplet;
    var name_parts = std.mem.splitScalar(u8, name, '.');
    const basename = name_parts.first();
    inline for (.{ "", "lib" }) |p| {
        const name_with_ext = try std.mem.concat(b.allocator, u8, &.{ p, basename, os.dynamicLibSuffix() });
        const dll_path = b.pathJoin(&.{
            ".build",
            "vcpkg_installed",
            triplet,
            if (debug_lib) "debug" else "",
            "bin",
            name_with_ext,
        });
        if (b.root.access(b.graph.io, dll_path, .{})) {
            // Copy the library to the install directory
            switch (install_dir) {
                .lib => b.getInstallStep().dependOn(&b.addInstallLibFile(b.path(dll_path), name_with_ext).step),
                else => b.getInstallStep().dependOn(&b.addInstallBinFile(b.path(dll_path), name_with_ext).step),
            }

            log.info("Installed dynamic {s} from VCPKG", .{name_with_ext});
            return name_with_ext;
        } else |_| {
            // install failed; the warning below covers it
        }
    } else {
        log.warn("Could not install dynamic {s} from VCPKG but maybe it is static or in system.", .{name});
    }
    return name;
}

fn linkGlew(
    c: *std.Build.Step.Compile,
    triplet: String,
    options: struct { prefer_system: bool, debug_lib: bool },
) !void {
    const prefer_system = options.prefer_system;
    const debug_lib = options.debug_lib;
    try addVcpkgInstalledPaths(c.step.owner, c, triplet, debug_lib);
    if (c.rootModuleTarget().os.tag == .windows) {
        c.root_module.linkSystemLibrary("gdi32", .{});
        const glew = if (debug_lib) "glew32d" else "glew32";
        c.root_module.linkSystemLibrary(glew, .{});
        // VCPKG on x64-windows-cross generates bin/glew32.dll but lib/libglew32.dll.a
        try linkVcpkgLibrary(c, debug_lib, .{ .name = glew, .triplet = triplet });
        _ = try installVcpkgLibrary(
            c.step.owner,
            if (c.kind == .lib) .lib else .bin,
            c.rootModuleTarget().os.tag,
            debug_lib,
            .{ .name = glew, .triplet = triplet },
        );
        c.root_module.linkSystemLibrary("opengl32", .{ .needed = true });
    } else if (prefer_system) {
        c.root_module.linkSystemLibrary("glew", .{ .preferred_link_mode = .dynamic });
    } else {
        if (!try linkVcpkgLibraryStatus(c, debug_lib, .{ .name = if (debug_lib) "glewd" else "glew", .triplet = triplet }))
            try linkVcpkgLibrary(c, debug_lib, .{ .name = if (debug_lib) "GLEWd" else "GLEW", .triplet = triplet }); // is sometimes capitalized
        c.root_module.linkSystemLibrary("GL", .{});
    }
}

fn winepath(alloc: std.mem.Allocator, io: std.Io, path: String, toWindows: bool) !String {
    const result = try std.process.run(alloc, io, .{ .argv = &.{ "winepath", if (toWindows) "-w" else "-u", path } });
    if (result.term == .exited) {
        if (result.term.exited == 0) {
            return std.mem.trim(u8, result.stdout, " \n\t");
        }
        log.err("Failed to run winepath with code {d}: {s}", .{ result.term.exited, result.stderr });
        return error.Winepath;
    } else {
        log.err("Failed to run winepath: {}", .{result.term});
        return error.Winepath;
    }
}

// TODO use zig.system.NativePaths
fn getLdConfigPath(b: *std.Build) String { // searches for libGL
    const output = b.run(&.{ "ldconfig", "-p" });
    defer b.allocator.free(output);
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        if (std.mem.find(u8, line, "libGL") != null) {
            if (std.mem.find(u8, line, "=>")) |arrow| {
                const gl_path = std.mem.trim(u8, line[arrow + 2 ..], " \n\t ");
                std.log.info("Found libGL at {s}", .{gl_path});
                return b.pathJoin(&.{ std.Io.Dir.path.dirname(gl_path) orelse "", "/" });
            }
        }
    }
    std.log.warn("Could not find libGL path", .{});
    return "/usr/lib/";
}

fn pathExists(io: std.Io, path: String) ?String {
    if (std.Io.Dir.accessAbsolute(io, path, .{})) {
        return path;
    } else |_| {
        return null;
    }
}

// zlinter-disable require_exhaustive_enum_switch - do not require all archs to be listed
fn hostToTargetPath(
    alloc: std.mem.Allocator,
    io: std.Io,
    target: std.Target.Os.Tag,
    options: struct { path: String, target_sysroot_in_host: String },
) !String {
    const path = options.path;
    const target_sysroot_in_host = options.target_sysroot_in_host;
    @setEvalBranchQuota(3000);
    if (target == builtin.os.tag) {
        return path;
    } else switch (target) {
        .windows => return winepath(alloc, io, path, true),
        .macos => if (std.mem.startsWith(u8, path, target_sysroot_in_host)) {
            return path[target_sysroot_in_host.len - 1 ..];
        } else if (try ctregex.search("/home/.*/.darling", .{}, path)) |found| {
            return path[found.slice.len..];
        } else return std.Io.Dir.path.join(alloc, &.{ "/Volumes/SystemRoot/", path }), // Darling
        else => return path,
    }
}

fn uppercaseFirstLetter(a: std.mem.Allocator, s: String) !String {
    if (s.len == 0) {
        return s;
    }
    return try std.mem.concat(a, u8, &.{ &.{std.ascii.toUpper(s[0])}, s[1..] });
}

fn defineForMSVC(module: *std.Build.Module, target: std.Target) void {
    module.addCMacro(switch (target.cpu.arch) {
        .x86_64 => "_AMD64_",
        .x86 => "_X86_",
        .arm, .armeb => "_ARM_",
        .aarch64, .aarch64_be => "_ARM64_",
        else => |t| @tagName(t),
    }, "1");
    module.addCMacro("MIDL_INTERFACE", "struct");
}

fn setOutputFormat(lib: *std.Build.Step.Compile, cmd: *std.Build.Step) !void {
    const b = lib.step.owner;
    switch (build_options.output) {
        .bc => {
            cmd.dependOn(&b.addInstallFileWithDir(lib.getEmittedLlvmBc(), .lib, "deshader.bc").step);
            lib.root_module.stack_check = false;
        },
        .ir => {
            cmd.dependOn(&b.addInstallFileWithDir(lib.getEmittedLlvmIr(), .lib, "deshader.ll").step);
            lib.root_module.stack_check = false;
        },
        .none => {
            cmd.dependOn(&lib.step);
            b.getInstallStep().dependOn(&lib.step);
        },
        else => {},
    }
}
