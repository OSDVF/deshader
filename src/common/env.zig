// Copyright (C) 2025  Ondřej Sabela
//
// SPDX-License-Identifier: LicenseRef-MITNC-1.1
// Rights-Reserved: TDM reserved under EU 2019/790 Art. 4(3), subject to LICENSE
//
// This file is part of Deshader and is licensed under the
// MIT + No Capture License (MITNC-1.1). See LICENSE.md for details.

const std = @import("std");
const builtin = @import("builtin");
const log = @import("log.zig").deshader_log;

const c = @import("c_sys");

// zlinter-disable: no_gloal_vars
/// zlinter-disable-next-line no_unsafe_undefined - call init() to assign
var env: std.process.Environ.Map = undefined;
/// zlinter-disable-next-line no_unsafe_undefined - call init() to assign
var allocator: std.mem.Allocator = undefined;
// zlinter-enable: no_gloal_vars

// zlinter-disable require_doc_comment
pub fn init(allocat: std.mem.Allocator) !void {
    const environ: std.process.Environ = .{ .block = if (builtin.target.os.tag == .windows)
        .global
    else
        .{ .slice = std.mem.span(@as([*:null]const ?[*:0]const u8, @ptrCast(std.c.environ))) } };
    env = try std.process.Environ.createMap(environ, allocat);
    allocator = allocat;
}

pub fn deinit() void {
    env.deinit();
}

const String = []const u8;

pub fn getMap() *const std.process.Environ.Map {
    return &env;
}

pub fn set(name: String, value: String) void {
    const with_sentinel_name = std.mem.concatWithSentinel(allocator, u8, &.{name}, 0) catch |err| {
        log.err("Failed to allocate memory for env {s}={s}: {any}", .{ name, value, err });
        return;
    };
    defer allocator.free(with_sentinel_name);
    const with_sentinel_value = std.mem.concatWithSentinel(allocator, u8, &.{value}, 0) catch |err| {
        log.err("Failed to allocate memory for env {s}={s}: {any}", .{ name, value, err });
        return;
    };
    defer allocator.free(with_sentinel_value);
    if (builtin.target.os.tag == .windows) {
        const result = c._putenv_s(with_sentinel_name, with_sentinel_value);
        if (result != 0) {
            log.err("Failed to set env {s}={s}: {d}", .{ name, value, result });
        }
    } else {
        const result: isize = c.setenv(with_sentinel_name, with_sentinel_value, 1);
        if (result != 0) {
            log.err("Failed to set env {s}={s}: {s}", .{ name, value, c.strerror(@backingInt(std.posix.errno(result))) });
        }
    }
    env.put(name, value) catch |err| {
        log.err("Failed to set env {s}={s}: {any}", .{ name, value, err });
    };
}

pub fn remove(name: String) void {
    const with_sentinel_name = std.mem.concatWithSentinel(allocator, u8, &.{name}, 0) catch |err| {
        log.err("Failed to allocate memory for unsetenv {s}: {any}", .{ name, err });
        return;
    };
    defer allocator.free(with_sentinel_name);
    if (builtin.target.os.tag == .windows) {
        const result = c._putenv_s(with_sentinel_name, "");
        if (result != 0) {
            log.err("Failed to remove env {s}: {d}", .{ name, result });
        }
    } else {
        const result = c.unsetenv(with_sentinel_name);
        if (result != 0) {
            log.err("Failed to remove env {s}: {s}", .{ name, c.strerror(@backingInt(std.posix.errno(result))) });
        }
    }
    _ = env.swapRemove(name);
}

pub fn get(name: String) ?String {
    return env.get(name);
}

/// Append to colon-separated list
pub fn appendList(name: String, value: String) !void {
    return appendListWith(name, value, ":");
}

pub fn appendListWith(name: String, value: String, separator: String) !void {
    const old = env.get(name);
    const new = if (old) |o| try allocator.print("{s}{s}{s}", .{ o, separator, value }) else value;
    defer if (old != null) allocator.free(new);

    set(name, new);
}

pub fn removeList(name: String, needle: String) !void {
    if (env.get(name)) |old| {
        var it = std.mem.splitScalar(u8, old, ':');
        var new: std.ArrayList(u8) = .empty;
        defer new.deinit(allocator);

        while (it.next()) |part| {
            if (std.mem.eql(u8, part, needle)) {
                continue;
            }
            if (new.items.len > 0) {
                try new.append(allocator, ':');
            }
            try new.appendSlice(allocator, part);
        }
        if (new.items.len == 0) {
            remove(name);
        } else {
            set(name, new.items);
        }
    }
}

pub const library_preload = switch (builtin.os.tag) {
    .macos => "DYLD_INSERT_LIBRARIES",
    .linux => "LD_PRELOAD",
    else => @compileError("Unsupported OS"),
};

pub fn isYes(s: ?String) bool {
    return if (s) |ys|
        std.ascii.eqlIgnoreCase(ys, "true") or std.ascii.eqlIgnoreCase(ys, "yes") or std.ascii.eqlIgnoreCase(ys, "y") or std.mem.eql(u8, ys, "1")
    else
        false;
}
// zlinter-enable require_doc_comment
