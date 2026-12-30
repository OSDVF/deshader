const std = @import("std");
const options = @import("options");

// zlinter-disable-next-line require_doc_comment
pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    const base_dir = try std.process.executableDirPathAlloc(init.io, allocator);
    defer allocator.free(base_dir);

    for (options.exampleNames) |example_name| {
        const example_path = try std.Io.Dir.path.join(allocator, &.{ base_dir, "deshader-examples", example_name });
        defer allocator.free(example_path);
        std.log.debug("spawning {s}", .{example_path});
        var child_process = try std.process.spawn(init.io, .{ .argv = &.{example_path} });

        printResult(try child_process.wait(init.io));
    }
}

fn printResult(term: std.process.Child.Term) void {
    switch (term) {
        .exited => |result| {
            if (result != 0) {
                std.log.warn("child exited with status code {}", .{result});
            }
        },
        .signal => |signal| {
            std.log.warn("child exited with signal {}", .{signal});
        },
        .stopped => |signal| {
            std.log.warn("child stopped with signal {}", .{signal});
        },
        .unknown => |status| {
            std.log.warn("child exited with unknown status {}", .{status});
        },
    }
}
