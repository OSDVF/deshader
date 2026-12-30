// Copyright (C) 2025  Ondřej Sabela
//
// SPDX-License-Identifier: LicenseRef-MITNC-1.1
// Rights-Reserved: TDM reserved under EU 2019/790 Art. 4(3), subject to LICENSE
//
// This file is part of Deshader and is licensed under the
// MIT + No Capture License (MITNC-1.1). See LICENSE.md for details.

//! Edit-time analysis. Wraps glsl_analyzer library
const std = @import("std");
const common = @import("common");
const analyzer = @import("glsl_analyzer");

//
// Server control
//
pub const uri_scheme = "deshader";
var server_thread: ?std.Thread = null;
// Valid only withing running server thread
// zlinter-disable-next-line no_unsafe_undefined - defined iff server_thread != null
pub var state: analyzer.main.State = undefined;

/// Starts the language server on the given port.
pub fn serverStart(port: u16) !void {
    if (server_thread != null) return error.AlreadyRunning;
    server_thread = try std.Thread.spawn(.{
        .allocator = common.allocator,
    }, serverThread, .{port});
    server_thread.?.setName(common.io, "LangSrv") catch {};
}

/// Stops the language server.
pub fn serverStop() !void {
    if (server_thread) |*t| {
        state.stop();
        t.join();
        server_thread = null;
    } else {
        return error.NotRunning;
    }
}

/// Returns whether the language server is currently running.
pub fn isRunning() bool {
    return server_thread != null;
}

/// Language server background thread function.
pub fn serverThread(port: u16) !void {
    var gpa = common.initGpa();
    defer _ = gpa.deinit();
    // the return value of analyzer.main.run() does not contain any specific information in case of running as server
    _ = try analyzer.main.run(common.io, gpa.allocator(), &state, .{
        .channel = .{ .ws = port },
        .scheme = uri_scheme ++ ":",
        .allow_reinit = true,
    });
}
