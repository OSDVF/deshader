const std = @import("std");
const deshader = @import("deshader");

// zlinter-disable-next-line require_doc_comment
pub fn main(init: std.process.Init) !void {
    std.log.info("Showing Deshader Library version from Zig", .{});
    var stdout_buf: [1024]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(init.io, &stdout_buf);
    const stdout: *std.Io.Writer = &stdout_writer.interface;

    var version: [*:0]const u8 = undefined;
    deshader.version(&version);
    try stdout.writeAll(std.mem.span(version));
    try stdout.writeAll("\n");
}
