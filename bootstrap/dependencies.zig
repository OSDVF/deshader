// Copyright (C) 2025  Ondřej Sabela
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU General Public License for more details.
//
// You should have received a copy of the GNU General Public License
// along with this program. If not, see <https://www.gnu.org/licenses/>.

//! `make`s opengl definitions, installs node.js dependencies for the editor and editor extension, and builds VCPKG dependencies for Windows

const std = @import("std");
const builtin = @import("builtin");
const String = []const u8;

step: std.Build.Step,
target: std.Target,
sub_steps: std.ArrayList(SubStep),
no_fail: bool = false,
env_map: *std.process.Environ.Map,
done: bool = false,

const SubStep = struct {
    name: String,
    args: ?[]const String = null,
    cwd: ?String = null,
    process: ?std.process.Child = null,
    // SAFETY: assigned after process is started
    progress_node: std.Progress.Node = undefined,
    create: ?*const fn (step: *std.Build.Step, progressNode: std.Progress.Node, arg: ?String) anyerror!void = null,
    arg: ?String = null,
    after: ?[]SubStep = null,

    fn deinit(self: *SubStep, allocator: std.mem.Allocator) void {
        if (self.args) |a|
            allocator.free(a);
        if (self.after) |a| {
            for (a) |*aa| {
                aa.deinit(allocator);
            }
            allocator.free(a);
        }
    }
};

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
        .step = std.Build.Step.init(
            .{
                .name = name,
                .makeFn = @This().doAll,
                .owner = b,
                .id = .custom,
            },
        ),
        .sub_steps = .empty,
    };
}

pub fn initSubprocess(self: *@This(), argv: []const String, cwd: ?String) !std.process.SpawnOptions {
    return .{
        // SAFETY: available after spawn
        .argv = argv,
        .cwd = if (cwd) |c| .{ .path = c } else .inherit,
        .environ_map = self.env_map,
        .uid = if (builtin.os.tag == .windows or builtin.os.tag == .wasi) {} else null,
        .gid = if (builtin.os.tag == .windows or builtin.os.tag == .wasi) {} else null,
        .pgid = if (builtin.os.tag == .windows or builtin.os.tag == .wasi) {} else null,
        .stdin = .ignore,
        .stdout = .inherit,
        .stderr = .inherit,
        .expand_arg0 = .no_expand,
    };
}

fn noFail(self: *@This(), step: String, err: anytype, location: ?std.builtin.SourceLocation) !void {
    std.log.err("Dependecy build step \"{s}\" failed: {}", .{ step, err });
    if (location) |l| {
        std.log.err("{s}:{}:{} ({s})", .{ l.file, l.line, l.column, l.fn_name });
    }
    if (!self.no_fail) {
        return self.step.fail("Dependency build \"{s}\" failed: {}", .{ step, err });
    }
}

pub fn doAll(step: *std.Build.Step, options: std.Build.Step.MakeOptions) anyerror!void {
    const self: *@This() = @fieldParentPtr("step", step);
    if (self.done) {
        std.log.debug("Dependencies already (being) built", .{});
    } else {
        defer self.done = true;
        defer self.env_map.deinit();
        defer self.step.owner.allocator.destroy(self.env_map);

        const node = options.progress_node.start("Dependencies", self.sub_steps.items.len);
        defer node.end();

        try self.doSubSteps(self.sub_steps.items, node);
        defer self.sub_steps.deinit(self.step.owner.allocator);
    }
}

pub fn editor(self: *@This()) !void {
    // Check for Bun

    // SAFETY: assigned after spawn
    var bun_out: u8 = undefined;
    if (self.step.owner.runAllowFail(&.{ "bun", "--version" }, &bun_out, .Inherit)) |output| check: {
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
    const deshaderVsCodeExt = "editor/deshader-vscode";
    const compile_verb = if (self.step.owner.release_mode == .off) "compile-dev" else "compile-prod";
    try self.sub_steps.append(self.step.owner.allocator, .{
        .name = "Installing node.js dependencies by Bun for deshader-vscode",
        .args = try self.step.owner.allocator.dupe(String, &.{ "bun", "install", "--frozen-lockfile" }),
        .cwd = deshaderVsCodeExt,
        .after = try self.step.owner.allocator.dupe(SubStep, &[_]SubStep{
            .{
                .name = "Compiling deshader-vscode extension",
                .args = try self.step.owner.allocator.dupe(String, &.{ "bun", compile_verb }),
                .cwd = deshaderVsCodeExt,
            },
        }),
    });
    try self.sub_steps.append(self.step.owner.allocator, .{
        .name = "Installing node.js dependencies by Bun for editor",
        .args = try self.step.owner.allocator.dupe(String, &.{ "bun", "install", "--frozen-lockfile", "--production" }),
        .cwd = "editor",
    });
}

/// TODO: how to get install dir when specifying custom triplet?
pub fn vcpkg(self: *@This(), triplet: String) !void {
    if (self.target.os.tag == .macos and builtin.os.tag != .macos) {
        compileInstallNameTool(self.step.owner);
    }
    const step = self.step;

    const sub_sub = try self.step.owner.allocator.dupe(SubStep, &[_]SubStep{SubStep{
        .name = "Rename VCPKG artifacts",
        .create = struct {
            // After building VCPKG libraries rename the output files
            fn create(step2: *std.Build.Step, _: std.Progress.Node, dir: ?String) anyerror!void {
                const debug = step2.owner.release_mode == .off;
                std.log.info("Renaming VCPKG artifacts", .{});
                const bin_path = step2.owner.pathJoin(&.{ ".build", "vcpkg_installed", dir.?, if (debug) "debug" else "", "bin" });
                defer step2.owner.allocator.free(bin_path);
                doOnEachFileIf(step2, bin_path, hasLibPrefix, removeLibPrefix) catch |err| std.log.err(
                    "{} at {?}",
                    .{ err, @errorReturnTrace() },
                );
                doOnEachFileIf(step2, bin_path, hasWrongSuffix, renameSuffix) catch |err| std.log.err("{} at {?}", .{ err, @errorReturnTrace() });
                const lib_path = step2.owner.pathJoin(&.{ ".build", "vcpkg_installed", dir.?, if (debug) "debug" else "", "lib" });
                defer step2.owner.allocator.free(lib_path);
                doOnEachFileIf(step2, lib_path, hasWrongSuffix, renameSuffix) catch |err| std.log.err("{} at {?}", .{ err, @errorReturnTrace() });
            }
        }.create,
        .arg = triplet,
    }});

    try self.sub_steps.append(self.step.owner.allocator, .{
        .name = "Building VCPKG dependencies",
        .args = step.owner.dupeStrings(&.{ "vcpkg", "install", "--triplet", triplet, "--x-install-root=.build/vcpkg_installed" }),
        .after = if (self.target.os.tag == .windows) sub_sub else null,
    });
}

fn doSubSteps(self: *@This(), sub_steps: []SubStep, progressNode: std.Progress.Node) !void {
    if (sub_steps.len == 0) std.log.warn("No dependencies to build", .{});
    // Spawn
    for (sub_steps) |*sub_step| {
        if (sub_step.create) |c| {
            try c(&self.step, progressNode, sub_step.arg);
        }
        if (sub_step.args) |args| {
            const spawn_options = try self.initSubprocess(args, sub_step.cwd);
            if (self.step.owner.verbose) {
                const joined = try std.mem.join(self.step.owner.allocator, " ", spawn_options.argv);
                defer self.step.owner.allocator.free(joined);
                std.log.info("Running: {s} in dir {any}", .{ joined, spawn_options.cwd });
            }
            if (std.process.spawn(self.step.owner.graph.io, spawn_options)) |child| {
                const sub_progress_node = progressNode.start(sub_step.name, 1);
                sub_step.process = child;
                sub_step.progress_node = sub_progress_node;
            } else |err| try self.noFail(sub_step.name, err, @src());
        }
    }

    // Wait
    for (sub_steps, 0..) |*sub_step, i| {
        if (sub_step.process) |*proc| {
            if (proc.wait(self.step.owner.graph.io)) |result| {
                if (result.exited != 0) {
                    std.log.err("Dependency build step \"{s}\" failed with exit code {d}", .{ sub_step.name, result.exited });
                }
                if (sub_step.after) |after| {
                    try self.doSubSteps(after, progressNode);
                }
            } else |err| try self.noFail(sub_step.name, err, @src());

            progressNode.setCompletedItems(i + 1);
            defer sub_step.progress_node.end();
        }
        defer sub_step.deinit(self.step.owner.allocator);
    }
}

fn doOnEachFileIf(step: *std.Build.Step, path: String, predicate: *const fn (name: String) bool, func: *const fn (
    alloc: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    file: std.Io.Dir.Entry,
) void) !void {
    var dir = try step.owner.build_root.handle.openDir(step.owner.graph.io, path, .{ .iterate = true });
    defer dir.close(step.owner.graph.io);
    var it = dir.iterateAssumeFirstIteration();
    while (try it.next(step.owner.graph.io)) |file| {
        if (file.kind == .file) {
            if (predicate(file.name)) {
                func(step.owner.allocator, step.owner.graph.io, dir, file);
            }
        }
    }
}

fn hasLibPrefix(name: String) bool {
    return std.mem.startsWith(u8, name, "lib") and !std.mem.endsWith(u8, name, ".a") and !std.mem.endsWith(u8, name, ".dll");
}

fn hasWrongSuffix(name: String) bool {
    return std.mem.endsWith(u8, name, "dll.a");
}

fn removeLibPrefix(_: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, file: std.Io.Dir.Entry) void {
    dir.rename(file.name, dir, file.name[3..], io) catch |err| {
        std.log.err("Could not rename prefix {s}: {}", .{ file.name, err });
    };
}

fn renameSuffix(alloc: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, file: std.Io.Dir.Entry) void {
    const new_name = std.mem.concat(
        alloc,
        u8,
        &.{ file.name[0 .. file.name.len - 5], if (file.name[file.name.len - 6] == '.') "" else ".", "lib" },
    ) catch @panic("OOM");
    defer alloc.free(new_name);
    dir.rename(file.name, dir, new_name, io) catch |err| {
        std.log.err("Could not rename suffix {s}: {}", .{ file.name, err });
    };
}

fn compileInstallNameTool(b: *std.Build) void { // is used within VCPKG and CMake build process when building for macOS
    _ = b.build_root.handle.access(b.graph.io, ".build/install_name_tool", .{}) catch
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
