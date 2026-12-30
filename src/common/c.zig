const std = @import("std");
const builtin = @import("builtin");
const c_sys = @import("c_sys");

const ZString = [:0]const u8;

/// Weakly linked from libc or windows kernel32
pub const c = struct {
    // zlinter-disable require_doc_comment
    pub fn dlerror() ?[*:0]const u8 {
        if (@extern(
            *const fn () callconv(.c) ?[*:0]u8,
            .{ .linkage = .weak, .name = "dlerror" },
        )) |sym| {
            return sym();
        }
        if (builtin.os.tag == .windows) {
            return lastError();
        }
        return null;
    }
    // zlinter-enable require_doc_comment

    var err_utf8: [614:0]u8 = undefined;
    /// NOTICE: uses global buffer for reading the error message, so copy the result before calling again
    /// (or to be sure that no other thread will use it)
    pub fn lastError() ZString {
        const err = std.os.windows.GetLastError();
        // 614 is the length of the longest windows error description
        var buf_wstr: [614:0]u16 = undefined;
        const len = c_sys.FormatMessageW(
            c_sys.FORMAT_MESSAGE_FROM_SYSTEM | c_sys.FORMAT_MESSAGE_IGNORE_INSERTS,
            null,
            @backingInt(err),
            (std.os.windows.LANG.NEUTRAL << 10) | std.os.windows.SUBLANG.DEFAULT,
            &buf_wstr,
            buf_wstr.len,
            null,
        );
        _ = std.unicode.utf16LeToUtf8(&err_utf8, buf_wstr[0..len]) catch unreachable;
        return err_utf8[0..len :0];
    }
    pub const dlsym = @extern(
        *const fn (handle: ?*anyopaque, symbol: [*:0]const u8) callconv(.c) ?*anyopaque,
        .{ .linkage = .weak, .name = "dlsym" },
    );
    pub const dlopen = @extern(*const fn (path: ?[*:0]const u8, mode: std.c.RTLD) callconv(.c) ?*anyopaque, .{
        .linkage = .weak,
        .name = "dlopen",
    });

    const DlDynLibError = error{ FileNotFound, NameTooLong };

    /// custom DlDynLib that uses weak dlsym and dlopen
    // zlinter-disable-next-line function_naming - resembles std.DynLib name
    pub fn DlDynLib(dlopen_sym: *const fn (path: ?[*:0]const u8, mode: std.c.RTLD) callconv(.c) ?*anyopaque) type {
        return struct {
            pub const Error = DlDynLibError;

            handle: *anyopaque,

            pub fn open(path: []const u8) Error!@This() {
                const path_c = try std.posix.toPosixPath(path);
                return openZ(&path_c);
            }

            pub fn openZ(path_c: [*:0]const u8) Error!@This() {
                return .{
                    .handle = dlopen_sym(path_c, .{ .LAZY = true }) orelse {
                        return error.FileNotFound;
                    },
                };
            }

            pub fn close(self: *@This()) void {
                switch (std.posix.errno(std.c.dlclose(self.handle))) {
                    .SUCCESS => return,
                    else => unreachable,
                }
            }

            pub fn lookup(self: *@This(), T: type, name: [:0]const u8) ?T {
                // dlsym (and other dl-functions) secretly take shadow parameter - return address on stack
                // https://gcc.gnu.org/bugzilla/show_bug.cgi?id=66826
                if (@call(.never_tail, dlsym orelse return null, .{ self.handle, name.ptr })) |symbol| {
                    return @as(T, @ptrCast(@alignCast(symbol)));
                } else {
                    return null;
                }
            }

            /// DlDynLib specific
            /// Returns human readable string describing most recent error than occurred from `lookup`
            /// or `null` if no error has occurred since initialization or when `getError` was last called.
            pub fn getError() ?[:0]const u8 {
                return std.mem.span(dlerror());
            }
        };
    }
};
