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

//! Parse output from `nm` or `dumpbin` and generate a list of symbols.

const std = @import("std");
const String = []const u8;

/// Adds a build step which parses the symbol enumerator output and returns the
/// generated Zig file.
pub fn addListGlProcs(
    b: *std.Build,
    symbols_output: std.Build.LazyPath,
    target: std.Target.Os.Tag,
    lib_names: []const String,
    symbol_prefixes: []const String,
) std.Build.LazyPath {
    const exe = b.addExecutable(.{
        .name = "deshader-list-gl-procs",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bootstrap/list_gl_procs.zig"),
            .target = b.graph.host,
            .optimize = .debug,
        }),
    });
    const run = b.addRunArtifact(exe);
    run.addArg("--target");
    run.addArg(@tagName(target));
    for (lib_names) |lib_name| {
        run.addArg("--lib");
        run.addArg(lib_name);
    }
    for (symbol_prefixes) |prefix| {
        run.addArg("--prefix");
        run.addArg(prefix);
    }
    run.addFileArg(symbols_output);
    return run.captureStdOut(.{ .basename = "procs.zig" });
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();

    var target: std.Target.Os.Tag = .linux;
    var lib_names: std.ArrayList(String) = .empty;
    var symbol_prefixes: std.ArrayList(String) = .empty;
    var symbols_path: ?String = null;

    var args = init.minimal.args.iterate();
    _ = args.next(); // executable name
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--target")) {
            const value = args.next() orelse return error.MissingValue;
            target = std.meta.stringToEnum(std.Target.Os.Tag, value) orelse return error.InvalidTarget;
        } else if (std.mem.eql(u8, arg, "--lib")) {
            try lib_names.append(arena, args.next() orelse return error.MissingValue);
        } else if (std.mem.eql(u8, arg, "--prefix")) {
            try symbol_prefixes.append(arena, args.next() orelse return error.MissingValue);
        } else {
            symbols_path = arg;
        }
    }
    const path = symbols_path orelse return error.MissingSymbolsPath;

    const symbols_file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer symbols_file.close(io);
    var buf: [1024 * 1024]u8 = undefined;
    var reader_wrapper = symbols_file.reader(io, &buf);
    const reader = &reader_wrapper.interface;
    var gl_procs = std.array_hash_map.String(void){};
    defer gl_procs.deinit(arena);
    while (try reader.takeDelimiter('\n')) |symbols_line| {
        // symbols_line is a slice from the buffer, no need to free unless it's an allocation
        var tokens = std.mem.tokenizeScalar(u8, symbols_line, ' ');

        const lib_name = tokens.next();
        const symbol_name_unix = tokens.next();
        if (target == .windows) {
            const offset = tokens.next();
            if (offset == null) { //one more not needed token for windows
                continue;
            }
        }
        if (lib_name == null or symbol_name_unix == null) {
            continue;
        }
        if (target == .windows) {
            const symbol_name_windows = tokens.next();
            if (symbol_name_windows == null) {
                continue;
            }
            for (symbol_prefixes.items) |prefix| {
                if (std.mem.startsWith(u8, symbol_name_windows.?, prefix)) {
                    try gl_procs.put(arena, try std.fmt.allocPrint(arena, "pub var {s}", .{symbol_name_windows.?}), {});
                }
            }
        } else for (lib_names.items) |self_lib_name| {
            if (std.mem.indexOf(u8, lib_name.?, self_lib_name) != null) {
                for (symbol_prefixes.items) |prefix| { // macOS symbols are prefixed with underscore
                    const symbol_name = if (target == .macos) symbol_name_unix.?[1..] else symbol_name_unix.?;
                    if (std.mem.startsWith(u8, symbol_name, prefix)) {
                        try gl_procs.put(arena, try std.fmt.allocPrint(arena, "pub var {s}", .{symbol_name_unix.?}), {});
                    }
                }
            }
        }
    }
    try gl_procs.put(arena, "", {});
    const output = try std.mem.join(arena, ":?*const anyopaque = undefined;\n", gl_procs.keys());

    var stdout_buf: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buf);
    try stdout_writer.interface.writeAll(output);
    try stdout_writer.interface.flush();
}
