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
            .PreferBuffer,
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
