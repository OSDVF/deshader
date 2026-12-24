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

//! Renames VCPKG artifacts so that Zig can link them.
//! Usage: `rename_vcpkg <root-dir> <triplet> <debug:0|1>`

const std = @import("std");
const String = []const u8;

pub fn addRenameVcpkg(b: *std.Build, triplet: String, debug: bool, after: ?*std.Build.Step) *std.Build.Step {
    const exe = b.addExecutable(.{
        .name = "deshader-rename-vcpkg",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bootstrap/rename_vcpkg.zig"),
            .target = b.graph.host,
            .optimize = .debug,
        }),
    });
    const run = b.addRunArtifact(exe);
    run.addArg(".");
    run.addArg(triplet);
    run.addArg(if (debug) "1" else "0");
    if (after) |a| run.step.dependOn(a);
    return &run.step;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;

    var args = init.minimal.args.iterate();
    _ = args.next(); // executable name
    const root = args.next() orelse return error.MissingRoot;
    const triplet = args.next() orelse return error.MissingTriplet;
    const debug = std.mem.eql(u8, args.next() orelse "0", "1");

    var root_dir = try std.Io.Dir.cwd().openDir(io, root, .{});
    defer root_dir.close(io);

    const base = try std.fs.path.join(init.gpa, &.{ ".build", "vcpkg_installed", triplet, if (debug) "debug" else "" });
    defer init.gpa.free(base);

    const bin_path = try std.fs.path.join(init.gpa, &.{ base, "bin" });
    defer init.gpa.free(bin_path);
    doOnEachFileIf(io, root_dir, bin_path, hasLibPrefix, removeLibPrefix) catch |err| std.log.err("{}", .{err});
    doOnEachFileIf(io, root_dir, bin_path, hasWrongSuffix, renameSuffix) catch |err| std.log.err("{}", .{err});

    const lib_path = try std.fs.path.join(init.gpa, &.{ base, "lib" });
    defer init.gpa.free(lib_path);
    doOnEachFileIf(io, root_dir, lib_path, hasWrongSuffix, renameSuffix) catch |err| std.log.err("{}", .{err});
}

fn doOnEachFileIf(
    io: std.Io,
    root: std.Io.Dir,
    path: String,
    predicate: *const fn (name: String) bool,
    func: *const fn (io: std.Io, dir: std.Io.Dir, file: std.Io.Dir.Entry) void,
) !void {
    var dir = try root.openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterateAssumeFirstIteration();
    while (try it.next(io)) |file| {
        if (file.kind == .file) {
            if (predicate(file.name)) {
                func(io, dir, file);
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

fn removeLibPrefix(io: std.Io, dir: std.Io.Dir, file: std.Io.Dir.Entry) void {
    dir.rename(file.name, dir, file.name[3..], io) catch |err| {
        std.log.err("Could not rename prefix {s}: {}", .{ file.name, err });
    };
}

fn renameSuffix(io: std.Io, dir: std.Io.Dir, file: std.Io.Dir.Entry) void {
    var buf: [std.fs.max_name_bytes]u8 = undefined;
    const new_name = std.fmt.bufPrint(
        &buf,
        "{s}{s}lib",
        .{ file.name[0 .. file.name.len - 5], if (file.name[file.name.len - 6] == '.') "" else "." },
    ) catch @panic("OOM");
    dir.rename(file.name, dir, new_name, io) catch |err| {
        std.log.err("Could not rename suffix {s}: {}", .{ file.name, err });
    };
}
