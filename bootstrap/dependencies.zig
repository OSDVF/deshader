// Copyright (C) 2025  Ondřej Sabela
//
// SPDX-License-Identifier: LicenseRef-MITNC-1.1
// Rights-Reserved: TDM reserved under EU 2019/790 Art. 4(3), subject to LICENSE
//
// This file is part of Deshader and is licensed under the
// MIT + No Capture License (MITNC-1.1). See LICENSE.md for details.

//! `make`s opengl definitions, installs node.js dependencies for the editor and editor extension, and builds VCPKG dependencies for Windows

const std = @import("std");
const builtin = @import("builtin");
const rename_vcpkg = @import("rename_vcpkg.zig");
const String = []const u8;

step: *std.Build.Step,
target: std.Target,
env_map: *std.process.Environ.Map,
has_vcpkg: bool = false,

/// Initializes a new dependency step.
pub fn init(b: *std.Build, name: String, target: std.Target, env: std.process.Environ.Map) !@This() {
    const env_copy = try b.allocator.create(std.process.Environ.Map);
    env_copy.* = std.process.Environ.Map.init(b.allocator);
    var it = env.iterator();
    while (it.next()) |entry| {
        try env_copy.put(entry.key_ptr.*, entry.value_ptr.*);
    }
    return @This(){
        .env_map = env_copy,
        .target = target,
        .step = b.step(name, "Build external dependencies"),
    };
}

/// Configures spawn options for running a subprocess within the dependency environment.
pub fn initSubprocess(self: *@This(), argv: []const String, cwd: ?String) !std.process.SpawnOptions {
    return .{
        .argv = argv,
        .cwd = if (cwd) |c| .{ .path = c } else .inherit,
        .environ_map = self.env_map,
        .uid = if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
            // no uid on Windows/WASI
        } else null,
        .gid = if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
            // no gid on Windows/WASI
        } else null,
        .pgid = if (builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
            // no pgid on Windows/WASI
        } else null,
        .stdin = .ignore,
        // Redirect stdout to stderr: at configure time this process's stdout is
        // the build configuration file, so inherited child output would corrupt it.
        .stdout = .{ .file = std.Io.File.stderr() },
        .stderr = .inherit,
        .expand_arg0 = .no_expand,
    };
}

fn applyEnv(self: *@This(), run: *std.Build.Step.Run) void {
    const map = run.getEnvMap();
    var it = self.env_map.iterator();
    while (it.next()) |entry| {
        map.put(entry.key_ptr.*, entry.value_ptr.*) catch @panic("OOM");
    }
}

/// Adds build steps for installing and building the editor and VS Code extension.
pub fn editor(self: *@This()) !void {
    const b = self.step.owner;

    // Check for Bun
    var exit_code: u8 = undefined;
    if (b.runAllowFail(&.{ "bun", "--version" }, &exit_code, .inherit)) |output| check: {
        const version = std.SemanticVersion.parse(std.mem.trim(u8, output, " \t\n")) catch |err| {
            std.log.err("Could not parse Bun version: {}", .{err});
            break :check;
        };
        if (version.order(.{ .major = 1, .minor = 1, .patch = 34 }) == .lt) {
            std.log.err(
                "Bun {d}.{d}.{d} is older than 1.1.34, please update it by running 'bun upgrade'",
                .{ version.major, version.minor, version.patch },
            );
        }
    } else |err| {
        std.log.info("Error when checking Bun version {})", .{err});
    }

    // Init
    const deshader_vscode_ext = "editor/deshader-vscode";
    const compile_verb = if (b.graph.release_mode == .off) "compile-dev" else "compile-prod";

    const ext_install = b.addSystemCommand(&.{ "bun", "install", "--frozen-lockfile" });
    ext_install.setCwd(b.path(deshader_vscode_ext));
    self.applyEnv(ext_install);

    const ext_compile = b.addSystemCommand(&.{ "bun", compile_verb });
    ext_compile.setCwd(b.path(deshader_vscode_ext));
    ext_compile.step.dependOn(&ext_install.step);
    self.applyEnv(ext_compile);
    self.step.dependOn(&ext_compile.step);

    const editor_install = b.addSystemCommand(&.{ "bun", "install", "--frozen-lockfile", "--production" });
    editor_install.setCwd(b.path("editor"));
    self.applyEnv(editor_install);
    self.step.dependOn(&editor_install.step);
}

/// TODO: how to get install dir when specifying custom triplet?
pub fn vcpkg(self: *@This(), triplet: String) !void {
    const b = self.step.owner;
    if (self.target.os.tag == .macos and builtin.target.os.tag != .macos) {
        _ = b.root.access(b.graph.io, ".build/install_name_tool", .{}) catch
            b.run(&.{
                b.graph.zig_exe,
                "c++",
                "bootstrap/install_name_tool/src/install_name_tool.cpp",
                "bootstrap/install_name_tool/src/patchelf.cpp",
                "-I",
                "bootstrap/install_name_tool/include",
                "-o",
                ".build/install_name_tool",
            });
    }

    const vcpkg_run = b.addSystemCommand(&.{ "vcpkg", "install", "--triplet", triplet, "--x-install-root=.build/vcpkg_installed" });
    self.applyEnv(vcpkg_run);
    self.step.dependOn(&vcpkg_run.step);
    if (self.target.os.tag == .windows) {
        self.step.dependOn(rename_vcpkg.addRenameVcpkg(b, triplet, b.graph.release_mode == .off, &vcpkg_run.step));
    }
    self.has_vcpkg = true;
}

/// Runs VCPKG immediately (at configure time). Used when VCPKG libraries are
/// required in order to configure the build.
pub fn runVcpkgNow(self: *@This(), triplet: String) !void {
    if (!self.has_vcpkg) try self.vcpkg(triplet);
    try self.runNow(&.{ "vcpkg", "install", "--triplet", triplet, "--x-install-root=.build/vcpkg_installed" }, null);
}

fn runNow(self: *@This(), argv: []const String, cwd: ?String) !void {
    const io = self.step.owner.graph.io;
    var child = try std.process.spawn(io, try self.initSubprocess(argv, cwd));
    const term = try child.wait(io);
    if (!term.success()) return error.DependencyBuildFailed;
}
