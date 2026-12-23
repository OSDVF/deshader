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
source: std.Build.LazyPath,
generatedFile: std.Build.GeneratedFile,

pub fn init(b: *std.Build, source: std.Build.LazyPath) !*@This() {
    var self = try b.allocator.create(@This());
    self.* = .{
        .source = source,
        .step = std.Build.Step.init(.{ .id = .custom, .makeFn = make, .name = "compress", .owner = b }),
        // SAFETY: assigned right after
        .generatedFile = undefined,
    };
    self.generatedFile = .{ .step = &self.step };
    return self;
}

fn make(step: *std.Build.Step, options: std.Build.Step.MakeOptions) anyerror!void {
    const self: *@This() = @fieldParentPtr("step", step);
    const node = options.progress_node.start(step.owner.fmt("compressing {s}", .{self.source.getPath(step.owner)}), 1);

    self.wrapped() catch |err| {
        try step.addError("compressing failed: {s} at {?}", .{ @errorName(err), @errorReturnTrace() });
    };

    defer node.end();
}

fn wrapped(self: *@This()) !void {
    var step = &self.step;
    const source = self.source.getPath(step.owner);
    const f = std.Io.Dir.openFileAbsolute(step.owner.graph.io, source, .{}) catch |e| {
        return step.fail("unable to open file '{s}': {s}", .{ source, @errorName(e) });
    };
    defer f.close(step.owner.graph.io);

    var reader = f.reader(self.step.owner.graph.io, &.{});

    const read = reader.interface.allocRemaining(self.step.owner.allocator, .limited(20 * 1024 * 1024)) catch |e| {
        return step.fail("unable to read file '{s}': {s}", .{ source, @errorName(e) });
    };
    var man = step.owner.graph.cache.obtain();
    defer man.deinit();
    // Random bytes to make unique. Refresh this with new random bytes when
    // implementation is modified in a non-backwards-compatible way.
    man.hash.add(@as(u32, 0xad95e922));
    man.hash.addBytes(read);
    const dest = step.owner.pathJoin(&.{ "c", "compressed", &man.hash.final(), std.fs.path.basename(source) });
    self.generatedFile.path = try step.owner.cache_root.join(self.step.owner.allocator, &.{dest});
    if (try step.cacheHitAndWatch(&man)) {
        // This is the hot path, success.
        return;
    }

    const dest_dirname = std.fs.path.dirname(dest).?;
    const dest_dir = step.owner.cache_root.handle.createDirPathOpen(self.step.owner.graph.io, dest_dirname, .{}) catch |err| {
        return step.fail("unable to make path '{}{s}': {s}", .{
            step.owner.cache_root, dest_dirname, @errorName(err),
        });
    };
    defer dest_dir.close(step.owner.graph.io);

    var rand_int: u64 = undefined;
    step.owner.graph.io.random(@ptrCast(&rand_int));
    const tmp_sub_path_dirname = "tmp" ++ std.Io.Dir.path.sep_str ++ std.fmt.hex(rand_int);
    const tmp_sub_path = try std.fs.path.join(
        step.owner.allocator,
        &.{ tmp_sub_path_dirname, std.fs.path.basename(dest) },
    );

    step.owner.cache_root.handle.createDirPath(self.step.owner.graph.io, tmp_sub_path_dirname) catch |err| {
        return step.fail("unable to make temporary directory '{}{s}': {s}", .{
            step.owner.cache_root, tmp_sub_path_dirname, @errorName(err),
        });
    };

    const file = try step.owner.cache_root.handle.createFile(step.owner.graph.io, tmp_sub_path, .{});
    var deflate_buf: [std.compress.flate.max_window_len * 2]u8 = undefined;
    var writer = file.writer(step.owner.graph.io, &.{});
    var compress = try std.compress.flate.Compress.init(&writer.interface, &deflate_buf, .gzip, .best);
    try compress.writer.writeAll(read);
    try compress.finish();
    try writer.flush();

    file.close(step.owner.graph.io);

    step.owner.cache_root.handle.rename(tmp_sub_path, dest_dir, std.fs.path.basename(dest), step.owner.graph.io) catch |err| {
        return step.fail("unable to rename options from '{}{s}' to '{}{s}': {s}", .{
            step.owner.cache_root, tmp_sub_path,
            step.owner.cache_root, dest,
            @errorName(err),
        });
    };

    try step.writeManifestAndWatch(&man);
}
