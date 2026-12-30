const std = @import("std");
const builtin = @import("builtin");
const log = @import("log.zig").deshader_log;

const String = []const u8;

const c = @import("c_sys");

/// Blocks until child process terminates and then cleans up all resources.
pub fn waitNoFail(io: std.Io, self: *std.process.Child) !std.process.Child.Term {
    return self.wait(io);
}

/// Waits for a process without failing and reports its status.
pub fn wailNoFailReport(io: std.Io, process: *std.process.Child) ?std.process.Child.Term {
    if (waitNoFail(io, process)) |term| {
        switch (term) {
            .exited => |status| {
                if (status != 0) {
                    log.err("Process {?} exited with status {d}", .{ process.id, status });
                }
            },
            .signal => |signal| {
                log.err("Process {?} terminated with signal {d}", .{ process.id, signal });
            },
            .stopped => |signal| {
                log.err("Process {?} stopped with signal {d}", .{ process.id, signal });
            },
            .unknown => |result| {
                log.err("Process {?} terminated with unknown result {d}", .{ process.id, result });
            },
        }
        return term;
    } else |err| {
        log.err("Failed to wait for process {?}: {}", .{ process.id, err });
    }
    return null;
}

/// Returns the current thread ID.
pub fn getSelfThreadId() if (builtin.target.os.tag == .windows) std.os.windows.HANDLE else std.c.pthread_t {
    if (builtin.target.os.tag == .windows) {
        return std.os.windows.GetCurrentThread();
    } else {
        return std.c.pthread_self();
    }
}

/// Returns the name of the current thread.
pub fn getSelfThreadName(io: std.Io, allocator: std.mem.Allocator) !String {
    var result_buffer: [std.Thread.max_name_len:0]u8 = undefined; // On POSIX, thread names are restricted to 16 bytes
    if (builtin.target.os.tag == .windows) {
        // zlinter-disable-next-line no_unsafe_undefined
        var buffer: [*c]std.os.windows.WCHAR = undefined;
        const result = c.GetThreadDescription(getSelfThreadId(), &buffer);
        if (result == 0) {
            return std.os.windows.unexpectedError(std.os.windows.GetLastError());
        }
        defer _ = c.LocalFree(buffer);
        const len = std.unicode.wtf16LeToWtf8(&result_buffer, std.mem.span(buffer));
        if (len == 0) {
            const exe_path = try selfExePath(io, allocator);
            defer allocator.free(exe_path);
            return allocator.dupe(u8, std.Io.Dir.path.basename(exe_path));
        }

        return allocator.dupe(u8, result_buffer[0..len]);
    } else {
        const err = if (builtin.link_libc)
            //including the null terminator
            std.c.pthread_getname_np(getSelfThreadId(), @ptrCast(&result_buffer), @as(u16, @intCast(result_buffer.len + 1)))
        else
            try std.posix.prctl(std.posix.PR.GET_NAME, .{@intFromPtr(&result_buffer)});

        switch (@as(std.c.E, @fromBackingInt(@intCast(err)))) {
            .SUCCESS => return allocator.dupe(u8, result_buffer[0..(std.mem.findScalar(u8, &result_buffer, 0) orelse 0) :0]),
            .RANGE => unreachable,
            else => |e| return std.posix.unexpectedErrno(e),
        }
    }
}

/// Wraps std.process.executablePathAlloc
pub fn selfExePath(io: std.Io, allocator: std.mem.Allocator) ![:0]const u8 {
    return try std.process.executablePathAlloc(io, allocator);
}
