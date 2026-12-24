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

//! Replaces the logo in the generated documentation index.html with the SVG icon.
//! Usage: `replace_icon <docs-dir> <icon-svg> <output-index-html>`

const std = @import("std");

pub fn addReplaceIcon(
    b: *std.Build,
    docs: std.Build.LazyPath,
    icon_svg: std.Build.LazyPath,
) std.Build.LazyPath {
    const exe = b.addExecutable(.{
        .name = "deshader-replace-icon",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bootstrap/replace_icon.zig"),
            .target = b.graph.host,
            .optimize = .debug,
        }),
    });
    const run = b.addRunArtifact(exe);
    run.addDirectoryArg(docs);
    run.addFileArg(icon_svg);
    return run.addOutputFileArg("index.html");
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    var args = init.minimal.args.iterate();
    _ = args.next(); // executable name
    const docs_dir = args.next() orelse return error.MissingDocsDir;
    const icon_path = args.next() orelse return error.MissingIconPath;
    const output_path = args.next() orelse return error.MissingOutputPath;

    const icon_file = try std.Io.Dir.cwd().openFile(io, icon_path, .{});
    defer icon_file.close(io);
    var icon_reader_buf: [4096]u8 = undefined;
    var icon_reader = icon_file.reader(io, &icon_reader_buf);
    const icon_bytes = try icon_reader.interface.allocRemaining(gpa, .limited(10_000_000));
    defer gpa.free(icon_bytes);

    const index_path = try std.fs.path.join(gpa, &.{ docs_dir, "index.html" });
    defer gpa.free(index_path);
    const source_bytes = try std.Io.Dir.cwd().readFileAlloc(io, index_path, gpa, .limited(50_000_000));
    defer gpa.free(source_bytes);

    const search = " class=\"logo\" href=\"#\">";
    const logo_start = std.mem.indexOf(u8, source_bytes, search) orelse return error.LogoNotFound;
    const after_open_tag = logo_start + search.len;
    const closing_tag = std.mem.indexOfPos(u8, source_bytes, after_open_tag, "</a>") orelse return error.ClosingTagNotFound;

    var output = std.ArrayList(u8).empty;
    defer output.deinit(gpa);
    try output.appendSlice(gpa, source_bytes[0..after_open_tag]);
    try output.appendSlice(gpa, icon_bytes);
    try output.appendSlice(gpa, source_bytes[closing_tag..]);

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = output_path, .data = output.items });
}
