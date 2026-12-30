// Copyright (C) 2025  Ondřej Sabela
//
// SPDX-License-Identifier: LicenseRef-MITNC-1.1
// Rights-Reserved: TDM reserved under EU 2019/790 Art. 4(3), subject to LICENSE
//
// This file is part of Deshader and is licensed under the
// MIT + No Capture License (MITNC-1.1). See LICENSE.md for details.

//! Replaces the logo in the generated documentation index.html with the SVG icon.
//! Usage: `replace_icon <docs-dir> <icon-svg> <output-index-html>`

const std = @import("std");

/// Adds a build step to replace the logo in documentation with the SVG icon.
pub fn addReplaceIcon(
    b: *std.Build,
    options: struct { docs: std.Build.LazyPath, icon_svg: std.Build.LazyPath },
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
    run.addDirectoryArg(options.docs);
    run.addFileArg(options.icon_svg);
    return run.addOutputFileArg("index.html");
}

// zlinter-disable-next-line require_doc_comment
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

    const index_path = try std.Io.Dir.path.join(gpa, &.{ docs_dir, "index.html" });
    defer gpa.free(index_path);
    const source_bytes = try std.Io.Dir.cwd().readFileAlloc(io, index_path, gpa, .limited(50_000_000));
    defer gpa.free(source_bytes);

    const search = " class=\"logo\" href=\"#\">";
    const logo_start = std.mem.find(u8, source_bytes, search) orelse return error.LogoNotFound;
    const after_open_tag = logo_start + search.len;
    const closing_tag = std.mem.findPos(u8, source_bytes, after_open_tag, "</a>") orelse return error.ClosingTagNotFound;

    var output = std.ArrayList(u8).empty;
    defer output.deinit(gpa);
    try output.appendSlice(gpa, source_bytes[0..after_open_tag]);
    try output.appendSlice(gpa, icon_bytes);
    try output.appendSlice(gpa, source_bytes[closing_tag..]);

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = output_path, .data = output.items });
}
