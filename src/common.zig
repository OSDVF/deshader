// Copyright (C) 2025  Ondřej Sabela
//
// SPDX-License-Identifier: LicenseRef-MITNC-1.1
// Rights-Reserved: TDM reserved under EU 2019/790 Art. 4(3), subject to LICENSE
//
// This file is part of Deshader and is licensed under the
// MIT + No Capture License (MITNC-1.1). See LICENSE.md for details.

const std = @import("std");
const builtin = @import("builtin");
const options = @import("options");

pub const logging = @import("common/log.zig");
pub const env = @import("common/env.zig");
pub const process = @import("common/process.zig");
pub const EventDispatcher = @import("common/event.zig").EventDispatcher;
pub const Waiter = @import("common/waiter.zig").Waiter;
pub const C = @import("common/c.zig").c;
pub const types = @import("common/types.zig");

const c = @import("c_sys");

pub const log = logging.DeshaderLog;

const String = []const u8;
const CString = [*:0]const u8;
const ZString = [:0]const u8;

pub const GPA = std.heap.DebugAllocator(if (options.memory_safety) |frames| .{
    .stack_trace_frames = frames,
} else .{
    .safety = false,
});

pub var gpa = GPA.init;
/// SAFETY: assigned in `init()`
pub var allocator: std.mem.Allocator = undefined;
/// SAFETY: assigned in `init()`
pub var io: std.Io = undefined;
pub var initialized = false;

/// Current wall-clock time in milliseconds since the epoch.
pub fn milliTimestamp() i64 {
    return std.Io.Clock.real.now(io).toMilliseconds();
}
var self_exe: ?[:0]const u8 = null;
pub const env_prefix = "DESHADER_";
pub const default_editor_port = "8080";
pub const default_editor_port_n = 8080;
pub const default_http_port = "8081";
pub const default_http_port_n = 8081;
pub const default_ws_port = "8082";
pub const default_ws_port_n = 8082;
pub const default_lsp_port = "8083";
pub const default_lsp_port_n = 8083;
pub const default_ws_url = "ws://127.0.0.1:" ++ default_ws_port;
pub const default_lsp_url = "ws://127.0.0.1:" ++ default_lsp_port;
pub const default_http_url = "http://127.0.0.1:" ++ default_http_port;

pub const null_trace = std.builtin.StackTrace{
    .index = 0,
    .instruction_addresses = &.{},
};

// SAFETY: assigned in init() before any use of io.
var threaded: std.Io.Threaded = undefined;

pub fn init() !void {
    if (!initialized) {
        allocator = gpa.allocator();
        try env.init(allocator);
        threaded = std.Io.Threaded.init(allocator, .{});
        io = threaded.io();
        initialized = true;
    }
}

pub fn deinit() void {
    if (self_exe) |path| {
        allocator.free(path);
        self_exe = null;
    }
    if (initialized) {
        _ = env.deinit();
        threaded.deinit();
        _ = gpa.deinit();
        initialized = false;
    }
}

pub fn joinInnerInnerZ(alloc: std.mem.Allocator, separator: []const u8, slices: [][]CString) std.mem.Allocator.Error![]u8 {
    // Calculate the total length of the resulting string.
    var lengths = try alloc.alloc(usize, slices.len * slices[0].len);
    defer alloc.free(lengths);

    const total_len = blk: {
        var sum: usize = separator.len * (slices.len * slices[0].len - 1);
        for (slices) |inner_slices| {
            for (inner_slices, 0..) |slice, i| {
                const len = std.mem.len(slice);
                sum += len;
                lengths[i] = len;
            }
        }
        break :blk sum;
    };

    // Allocate memory for the resulting string.
    const buf = try alloc.alloc(u8, total_len);
    errdefer alloc.free(buf);

    // Build the resulting string.
    var buf_index: usize = 0;
    for (slices) |inner_slices| {
        var first_inner = true;
        for (inner_slices, 0..) |slice, i| {
            if (!first_inner) {
                std.mem.copyForwards(u8, buf[buf_index..], separator);
                buf_index += separator.len;
            } else {
                first_inner = false;
            }
            copyForwardsZ(u8, buf[buf_index..], slice, lengths[i]);
            buf_index += lengths[i];
        }
    }

    // No need for shrink since buf is exactly the correct size.
    return buf;
}
pub fn joinInnerZ(alloc: std.mem.Allocator, separator: []const u8, slices: []const ?CString) std.mem.Allocator.Error![]u8 {
    if (slices.len == 0) return &[0]u8{};
    var lengths = try alloc.alloc(usize, slices.len);
    defer alloc.free(lengths);

    const total_len = blk: {
        var sum: usize = separator.len * (slices.len - 1);
        for (slices, 0..) |slice, i| {
            if (slice) |yes_slice| {
                const len = std.mem.len(yes_slice);
                sum += len;
                lengths[i] = len;
            }
        }
        break :blk sum;
    };

    const buf = try alloc.alloc(u8, total_len);
    errdefer alloc.free(buf);

    var buf_index: usize = 0;
    if (slices[0]) |yes_slice| {
        @memcpy(buf, yes_slice);
        buf_index = lengths[0];
    }
    for (slices[1..], 1..) |slice, i| {
        if (slice) |yes_slice| {
            std.mem.copyForwards(u8, buf[buf_index..], separator);
            buf_index += separator.len;
            copyForwardsZ(u8, buf[buf_index..], yes_slice, lengths[i]);
            buf_index += lengths[i];
        }
    }

    // No need for shrink since buf is exactly the correct size.
    return buf;
}

test "joinInnerZ Empty" {
    const alloc = std.testing.allocator;
    const separator = "\n";
    const slices = [_]CString{};
    const result = try joinInnerZ(alloc, separator, &slices);
    defer alloc.free(result);
    const expected: String = "";
    try std.testing.expectEqualStrings(expected, result);
}

test "joinInnerZ Non-Empty" {
    const alloc = std.testing.allocator;
    const separator = "\n";
    const slices = [_]CString{ "a", "b", "c" };
    const result = try joinInnerZ(alloc, separator, &slices);
    defer alloc.free(result);
    const expected: String = "a\nb\nc";
    try std.testing.expectEqualStrings(expected, result);
}

pub fn copyForwardsZ(comptime T: type, dest: []T, source: [*]const T, source_len: usize) void {
    for (dest[0..source_len], source) |*d, s| d.* = s;
}

/// Spawns a short-lived server to check for port availability
pub fn isPortFree(address: ?String, port: u16) !bool {
    const check = try std.Io.net.IpAddress.parseIp4(address orelse "0.0.0.0", port);
    var server = check.listen(io, .{}) catch |err| switch (err) {
        error.AddressInUse => return false,
        else => return err,
    };
    server.deinit(io);
    return true;
}

// SAFETY: assigned by the `callback` function
var so_path: [:0]const u8 = undefined;
fn callback(info: ?*const c.struct_dl_phdr_info, _: usize, _: ?*anyopaque) callconv(.c) c_int {
    if (info) |i| if (i.dlpi_name[0] != 0) {
        const s = std.mem.span(i.dlpi_name);
        if (std.mem.endsWith(u8, s, options.deshaderLibName)) {
            so_path = s;
            return 1;
        }
    };
    return 0;
}

/// Gets the path of the Deshader DLL
pub fn selfDllPathAlloc(a: std.mem.Allocator, concat_with: String) !String {
    if (builtin.os.tag == .windows) {
        // SAFETY: assigned right after
        var hm: [*c]c.struct_HINSTANCE__ = undefined;
        if (c.GetModuleHandleExW(c.GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
            c.GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT, @ptrCast(&options.version), &hm) != 0)
        {
            var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const length = c.GetModuleFileNameA(hm, &path, std.fs.max_path_bytes);
            if (length == 0) {
                return std.os.windows.unexpectedError(std.os.windows.GetLastError());
            } else {
                return try std.mem.concat(a, u8, &.{
                    if (std.Io.Dir.readLinkAbsolute(io, path[0..length], &path)) |full_len| path[0..full_len] else |_| path[0..length],
                    concat_with,
                });
            }
        } else {
            return std.os.windows.unexpectedError(std.os.windows.GetLastError());
        }
    } else if (builtin.os.tag == .linux) {
        _ = c.dl_iterate_phdr(callback, null);
    } else {
        // SAFETY: assigned right after
        var info: c.Dl_info = undefined;
        if (c.dladdr(@ptrCast(&options.version), &info) == 0) {
            return error.DlAddr;
        } else {
            return a.dupe(u8, std.mem.span(info.dli_fname));
        }
    }
    return a.dupe(u8, so_path);
}

/// Wraps std.fs.selfExePathAlloc or gets argv[0] on Windows to workaround Wine bug
pub fn selfExePath() !String {
    if (self_exe) |path| {
        return path;
    }
    self_exe = try process.selfExePath(io, allocator);
    return self_exe.?;
}

pub fn LoadLibraryEx(path_or_name: String, only_system: bool) !std.os.windows.HMODULE {
    if (!only_system) {
        if (std.fs.path.dirname(path_or_name)) |dirname| {
            const dir = try std.unicode.utf8ToUtf16LeAllocZ(allocator, dirname);
            defer allocator.free(dir);
            if (c.AddDllDirectory(dir) == null) {
                log.err("Failed to add DLL directory {s}: {}", .{ dirname, std.os.windows.GetLastError() });
            }
        }
    }
    const path_w = (try std.Io.Threaded.sliceToPrefixedFileW(null, std.fs.path.basename(path_or_name), .{})).span().ptr;
    var offset: usize = 0;
    if (path_w[0] == '\\' and path_w[1] == '?' and path_w[2] == '?' and path_w[3] == '\\') {
        // + 4 to skip over the \??\
        offset = 4;
    }
    const handle = c.LoadLibraryExW(path_w + offset, null, if (only_system) c.LOAD_LIBRARY_SEARCH_SYSTEM32 else c.LOAD_LIBRARY_SEARCH_DEFAULT_DIRS);
    if (handle == null) {
        return std.os.windows.unexpectedError(std.os.windows.GetLastError());
    }
    return @ptrCast(handle.?);
}

/// Windows implementation of dynamic library loading with the same interface as
/// `std.DynLib`, which no longer supports Windows as of Zig 0.17.
pub const WinDynLib = struct {
    dll: std.os.windows.HMODULE,

    /// Trusts the file. Malicious file will be able to execute arbitrary code.
    pub fn open(path: String) !@This() {
        return .{ .dll = try LoadLibraryEx(path, false) };
    }

    pub fn close(self: *@This()) void {
        // @ptrFromInt instead of @ptrCast: std's HMODULE is align(1) but c_sys's is align(4).
        _ = c.FreeLibrary(@ptrFromInt(@intFromPtr(self.dll)));
        // SAFETY: marks the closed handle as invalid so it cannot be reused.
        self.* = undefined;
    }

    pub fn lookup(self: *@This(), comptime T: type, name: [:0]const u8) ?T {
        const sym = c.GetProcAddress(@ptrFromInt(@intFromPtr(self.dll)), name) orelse return null;
        return @as(T, @ptrCast(@alignCast(sym)));
    }
};

pub fn getFullPath(alloc: std.mem.Allocator, path: String) !ZString {
    if (builtin.os.tag == .windows) {
        const path16 = try std.Io.Threaded.sliceToPrefixedFileW(null, path, .{});
        var buffer: [std.fs.max_path_bytes:0]u16 = undefined;
        const length = c.GetFullPathNameW(path16.span().ptr, std.fs.max_path_bytes, &buffer, null);
        if (length == 0) {
            return std.os.windows.unexpectedError(std.os.windows.GetLastError());
        }
        return try std.unicode.wtf16LeToWtf8AllocZ(alloc, buffer[0..length]);
    } else {
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const len = try std.Io.Dir.cwd().realPathFile(io, path, &buffer);
        return try alloc.dupeSentinel(u8, buffer[0..len], 0);
    }
}

pub fn readLinkAbsolute(alloc: std.mem.Allocator, path: String) !String {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try std.Io.Dir.readLinkAbsolute(io, path, &buffer);
    return alloc.dupe(u8, buffer[0..len]);
}

/// Handles WINE workaround
pub fn symlinkOrCopy(cwd: std.Io.Dir, target_path: String, symlink_path: String) !void {
    (blk: {
        if (env.get("WINELOADER") != null) {
            break :blk error.Wine;
        }
        break :blk cwd.symLink(io, target_path, symlink_path, .{});
    }) catch |err| {
        if (err == error.PathAlreadyExists or @errorName(err).len == "Wine".len) {
            // Workaround for Wine bugs
            if (cwd.updateFile(io, target_path, cwd, symlink_path, .{})) |status| {
                if (status == .stale) {
                    log.info("Copied from {s} to {s}", .{ target_path, symlink_path });
                } else {
                    log.debug("{s} is still fresh.", .{symlink_path});
                }
            } else |_| {
                try cwd.copyFile(target_path, cwd, symlink_path, io, .{});
            }
        } else {
            return err;
        }
    };
}

pub fn oneStartsWithOtherNotEqual(a: String, b: String) bool {
    if (a.len < b.len) {
        return std.mem.eql(u8, a, b[0..a.len]);
    } else if (a.len > b.len) {
        return std.mem.eql(u8, a[0..b.len], b);
    } else {
        return !std.mem.eql(u8, a, b);
    }
}

pub const ArgumentsMap = std.StringHashMapUnmanaged(String);
pub fn queryToArgsMap(allocato: std.mem.Allocator, query: []const u8) !ArgumentsMap {
    var list = ArgumentsMap{};
    var iterator = std.mem.splitScalar(u8, query, '&');
    while (iterator.next()) |arg| {
        var arg_iterator = std.mem.splitScalar(u8, arg, '=');
        const key = arg_iterator.first();
        const value = arg_iterator.rest();
        try list.put(allocato, key, std.Uri.percentDecodeInPlace(@constCast(value)));
    }
    return list;
}

pub fn argsFromFullCommand(alloc: std.mem.Allocator, uri: String) !?ArgumentsMap {
    var command_query = std.mem.splitScalar(u8, uri, '?');
    _ = command_query.first();
    const query = command_query.rest();
    return if (query.len > 0) try queryToArgsMap(alloc, @constCast(query)) else null;
}

pub const CliArgsIterator = struct {
    i: usize = 0,
    s: String,
    pub fn next(self: *@This()) ?String {
        var token: ?String = null;
        if (self.i < self.s.len) {
            if (self.s[self.i] == '"') {
                var end = self.i + 1;
                while (end < self.s.len) {
                    if (self.s[end] == '\\' and end + 1 < self.s.len and self.s[end + 1] == '"') {
                        end += 2;
                    } else if (self.s[end] == '"') {
                        break;
                    } else {
                        end += 1;
                    }
                }
                if (end >= self.s.len) return null;
                token = self.s[self.i + 1 .. end];
                self.i = end + 1;
            } else {
                const end = std.mem.indexOfScalar(u8, self.s[self.i..], ' ') orelse (self.s.len - self.i);
                token = self.s[self.i .. self.i + end];
                self.i += end;
            }
            if (self.i < self.s.len and self.s[self.i] == ' ') {
                self.i += 1;
            }
        }
        return token;
    }
};

pub fn nullOrEmpty(s: ?String) bool {
    return if (s) |ys| ys.len == 0 else true;
}

pub fn indexOfSliceMember(comptime T: type, slice: []const T, needle: *const T) ?usize {
    for (slice) |*entry| {
        if (entry == needle) {
            return (@intFromPtr(entry) - @intFromPtr(slice.ptr)) / @sizeOf(T);
        }
    }
    return null;
}

/// Returns true if both arguments are null or if both are not null
pub fn nullEq(a: anytype, b: anytype) bool {
    return (a == null and b == null) or (a != null and b != null);
}

pub fn nullishEq(comptime T: type, maybe_a: ?T, maybe_b: ?T) bool {
    return if (maybe_a) |a| if (maybe_b) |b| switch (@typeInfo(T)) {
        .pointer => |s| std.mem.eql(s.child, a, b),
        else => a == b,
    } else false else maybe_b == null;
}

pub fn noTrailingSlash(path: String) String {
    return if (path[path.len - 1] == '/') path[0 .. path.len - 1] else path;
}

/// Resize or realloc if the resize was unsuccessful
pub fn resize(allocat: std.mem.Allocator, array: anytype, new_size: usize) !@TypeOf(array) {
    if (allocat.resize(array, new_size)) {
        return array[0..new_size];
    } else {
        const new = try allocat.realloc(array, new_size);
        @memcpy(new, array);
        return new;
    }
}

/// Beware, hashing pointers is a footgun, because objects can move around in memory.
/// Use this only for pointers that are not going to be moved around.
// zwanzig false positive: T is used in the returned struct (e.g. `key: T`).
// zwanzig-disable: unused-parameter
pub fn AddressContext(comptime T: type) type {
    return struct {
        pub fn hash(_: @This(), key: T) u32 {
            return @truncate(@intFromPtr(key));
        }
        pub fn eql(_: @This(), a: T, b: T) bool {
            return @intFromPtr(a) == @intFromPtr(b);
        }
    };
}
// zwanzig-enable: unused-parameter

pub fn ArrayAddressContext(comptime T: type) type {
    return struct {
        pub fn hash(_: @This(), key: T) u32 {
            return AddressContext(T).hash(.{}, key);
        }
        pub fn eql(_: @This(), a: T, b: T, _: usize) bool {
            return @intFromPtr(a) == @intFromPtr(b);
        }
    };
}

/// Variable length array with a maximum length.
/// Backed by a fixed size array.
// zwanzig false positive: T is used in the returned struct (`raw: [n]T`).
// zwanzig-disable: unused-parameter
pub fn VariableArray(comptime T: type, comptime max_length: comptime_int) type {
    return struct {
        /// The backing array. Has always the `MaxLength` size.
        raw: [max_length]T,
        len: usize,

        pub fn init(data: anytype) !@This() {
            if (data.len > max_length) {
                return Error.LengthExceeded;
            }
            // SAFETY: all feilds are initialized
            var this: @This() = undefined;
            const info = @typeInfo(@TypeOf(data));
            switch (info) {
                .array => |a| {
                    if (a.len > max_length) {
                        @compileError(std.fmt.comptimePrint("VariableArray only supports arrays of length <= {d}", .{max_length}));
                    }
                    this.len = a.len;
                    @memcpy(this.raw[0..a.len], data[0..a.len]);
                },
                .pointer => {
                    @memcpy(this.raw[0..data.len], data);
                },
                .@"struct" => |s| { //tuple
                    if (!s.is_tuple) {
                        @compileError("VariableArray only supports tuples or slice initializers");
                    }
                    inline for (data, 0..) |entry, i| {
                        this.raw[i] = entry;
                    }
                    this.len = s.field_types.len;
                },
                else => {
                    @compileError("VariableArray only supports tuples or slice initializers (tried to use " ++ @typeName(@TypeOf(data)) ++ ")");
                },
            }
            return this;
        }

        /// Converts the variable array to a slice.
        /// WARNING: the slice is valid only for the lifetime of the variable array.
        pub fn slice(self: *const @This()) []const T {
            return self.raw[0..self.len];
        }

        pub const Error = error{LengthExceeded};
        pub const MaxLength = max_length;
        pub const Type = T;
    };
}
// zwanzig-enable: unused-parameter
