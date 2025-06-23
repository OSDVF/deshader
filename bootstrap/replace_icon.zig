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

const std = @import("std");

step: std.Build.Step,
docs: std.Build.LazyPath,
max_size: usize = 10_000_000,
icon: std.Build.LazyPath,
generated_index_html: std.Build.GeneratedFile,

/// The documentation generation step must be manually added to dependencies of this step to ensure that the generated docs are available before
/// this step is executed.
pub fn create(b: *std.Build, docs: std.Build.LazyPath, icon_svg: std.Build.LazyPath) !*@This() {
    const self = try b.allocator.create(@This());
    self.* = .{
        .docs = docs,
        .step = std.Build.Step.init(.{ .id = .custom, .makeFn = make, .name = "replace_icon", .owner = b }),
        // SAFETY: assigned right after
        .generated_index_html = undefined,
        .icon = icon_svg,
    };
    self.generated_index_html = .{ .step = &self.step };
    docs.addStepDependencies(&self.step);
    icon_svg.addStepDependencies(&self.step);
    return self;
}

fn make(step: *std.Build.Step, options: std.Build.Step.MakeOptions) anyerror!void {
    const self: *@This() = @fieldParentPtr("step", step);
    const node = options.progress_node.start(step.owner.fmt("replacing icon {s}", .{self.docs.getPath(step.owner)}), 1);

    self.wrapped() catch |err| {
        try step.addError("replacing icon failed: {s} at {?}", .{ @errorName(err), @errorReturnTrace() });
    };

    defer node.end();
}

fn wrapped(self: *@This()) !void {
    const b = self.step.owner;

    const icon_path = self.icon.getPath(b);
    const icon = try std.fs.openFileAbsolute(icon_path, .{});
    defer icon.close();
    const icon_bytes = try icon.readToEndAlloc(b.allocator, self.max_size);
    defer b.allocator.free(icon_bytes);

    var man = b.graph.cache.obtain();
    defer man.deinit();
    // Random bytes to make unique. Refresh this with new random bytes when
    // implementation is modified in a non-backwards-compatible way.
    man.hash.add(@as(u32, 0xeace4));
    man.hash.addBytes(icon_bytes);
    const dest = b.pathJoin(&.{ "tmp", &man.hash.final(), "index.html" });
    self.generated_index_html.path = try b.cache_root.join(b.allocator, &.{dest});
    if (try self.step.cacheHitAndWatch(&man)) {
        // This is the hot path, success.
        return;
    }

    const dest_dirname = std.fs.path.dirname(dest).?;
    b.cache_root.handle.makePath(dest_dirname) catch |err| {
        return self.step.fail("unable to make path '{}{s}': {s}", .{
            b.cache_root, dest_dirname, @errorName(err),
        });
    };

    const dest_file = try b.cache_root.handle.createFile(dest, .{});
    defer dest_file.close();

    const source_path = b.pathJoin(&.{ self.docs.getPath(b), "index.html" });
    const source = try std.fs.openFileAbsolute(source_path, .{});
    defer source.close();

    var source_reader = source.reader();
    const search = " class=\"logo\" href=\"#\">";

    const dest_writer = dest_file.writer();
    while (source_reader.readBytesNoEof(search.len)) |searched| { //hope that the file will not begin with this
        try dest_file.writeAll(&searched);
        if (std.mem.eql(u8, &searched, search)) {
            break;
        }
        while (source_reader.readByte()) |read| {
            _ = try dest_file.write(&.{read});
            if (read == 'a') break;
            try source_reader.streamUntilDelimiter(dest_writer, '<', null);
            try dest_file.writeAll("<");
        } else |_| return self.step.fail("Failed to find <a> tag in the source file", .{});
    } else |_| return self.step.fail("Failed to find class logo in the source file", .{});

    _ = try dest_file.write("\n");

    // write the icon replacemend
    try dest_file.writeAll(icon_bytes);

    while (!std.mem.eql(u8, &try source_reader.readBytesNoEof(2), "a>")) { // find the end of the link
        try source_reader.skipUntilDelimiterOrEof('/');
    }

    try dest_file.writeAll("\n</a>");

    // write the rest
    while (source_reader.readByte() catch null) |byte| {
        _ = try dest_file.write(&.{byte});
    }

    try self.step.writeManifestAndWatch(&man);
}
