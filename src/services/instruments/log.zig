// Copyright (C) 2025  Ondřej Sabela
//
// SPDX-License-Identifier: LicenseRef-MITNC-1.1
// Rights-Reserved: TDM reserved under EU 2019/790 Art. 4(3), subject to LICENSE
//
// This file is part of Deshader and is licensed under the
// MIT + No Capture License (MITNC-1.1). See LICENSE.md for details.

const std = @import("std");
const Processor = @import("../processor.zig");

pub const id: Processor.Instrument.ID = 0x106;

const storage_name = Processor.templates.prefix ++ "log";
const cursor_name = storage_name ++ Processor.templates.cursor;

pub const default_max_length = 32;

/// Log storage length (shared for all shader stages when using buffers). The values is not in this instrument frontend,
/// but should be instead used in the backend.
pub fn maxLength(channels: *Processor.StageChannels, allocator: std.mem.Allocator) !*usize {
    // Stored as a raw numeric value instead of a pointer
    return @ptrCast((try channels.controls.getOrPutValue(allocator, id, @ptrFromInt(default_max_length))).value_ptr);
}

pub fn setup(processor: *Processor) anyerror!void {
    if (processor.config.support.buffers) {
        const stor = try processor.addStorage(
            id,
            .prefer_buffer,
            .@"4U32",
            null,
            null,
        );
        stor.size = @max(stor.size, (try maxLength(processor.config.stage, processor.config.allocator)).*, processor.threads_total);
        try processor.insertInterface(try processor.print(
            \\layout(std430, binding={d}) restrict writeonly buffer DeshaderLog {{
        ++ "uint " ++ cursor_name ++ ";\n" //
        ++ "uint " ++ storage_name ++ "[];\n" ++ //
            \\}};
            \\
        , .{
            stor.location.buffer.binding,
        }));
    }
}
