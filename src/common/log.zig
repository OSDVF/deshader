// Copyright (C) 2025  Ondřej Sabela
//
// SPDX-License-Identifier: LicenseRef-MITNC-1.1
// Rights-Reserved: TDM reserved under EU 2019/790 Art. 4(3), subject to LICENSE
//
// This file is part of Deshader and is licensed under the
// MIT + No Capture License (MITNC-1.1). See LICENSE.md for details.

const std = @import("std");
const options = @import("options");
const common = @import("../common.zig");

pub const deshader_log = std.log.scoped(.Deshader);
// zlinter-disable-next-line declaration_naming
pub var log_listener: ?*const fn (level: std.log.Level, scope: []const u8, message: []const u8) void = null;

/// Custom logging function that forwards messages to both the standard logger and the log listener.
pub fn logFn(comptime level: std.log.Level, comptime scope: @TypeOf(.EnumLiteral), comptime format: []const u8, args: anytype) void {
    if (log_listener != null) {
        if (common.allocator.print(format, args)) |message| {
            log_listener.?(level, @tagName(scope), message);
        } else |err| {
            _ = err catch {};
        }
    }
    std.log.defaultLog(level, scope, format, args);
}
// zlinter-disable-next-line require_doc_comment
pub const std_options = std.Options{
    .logFn = logFn,
    .log_level = switch (options.log_level) {
        .err => .err,
        .warn => .warn,
        .info => .info,
        .debug => .debug,
        .default => std.log.default_level,
    },
};
