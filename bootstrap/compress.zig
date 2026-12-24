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

//! Compresses a file into a zlib stream. Usable both as a build helper and as
//! a standalone executable: `compress <input> <output>`.

const std = @import("std");

/// Adds a build step which compresses `source`. Use `.output` as the generated
/// file and `.run` to add extra dependencies.
pub fn addCompressedFile(b: *std.Build, source: std.Build.LazyPath) struct {
    run: *std.Build.Step.Run,
    output: std.Build.LazyPath,
} {
    const exe = b.addExecutable(.{
        .name = "deshader-compress",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bootstrap/compress.zig"),
            .target = b.graph.host,
            .optimize = .debug,
        }),
    });
    const run = b.addRunArtifact(exe);
    run.addFileArg(source);
    return .{ .run = run, .output = run.addOutputFileArg("compressed") };
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    var args = init.minimal.args.iterate();
    _ = args.next(); // executable name
    const input_path = args.next() orelse return error.MissingInputPath;
    const output_path = args.next() orelse return error.MissingOutputPath;

    const input = try std.Io.Dir.cwd().readFileAlloc(io, input_path, gpa, .limited(20 * 1024 * 1024));
    defer gpa.free(input);

    var file = try std.Io.Dir.cwd().createFile(io, output_path, .{});
    defer file.close(io);
    var write_buf: [4096]u8 = undefined;
    var file_writer = file.writer(io, &write_buf);
    const out = &file_writer.interface;

    var deflate_buf: [std.compress.flate.max_window_len]u8 = undefined;
    var compress = try std.compress.flate.Compress.init(out, &deflate_buf, .zlib, .best);
    try compress.writer.writeAll(input);
    try compress.finish();
    try out.flush();
}
