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

//! A simple instrument that adds #pragma debug statements to the top of the shader when enabled
//!
const decls = @import("../../declarations.zig");
const frontend = @import("../frontend.zig");
const Processor = @import("../processor.zig");

pub const id: Processor.Instrument.ID = 0xDEB06;

pub fn isEnabled(channels: anytype) ?*bool {
    return channels.getControl(*bool, id);
}

fn createEnabledControl(processor: *Processor) !Processor.VarResult(bool) {
    return processor.controlVar(id, bool, false, true);
}

pub fn deinitStage(stage: *decls.types.Stage) anyerror!void {
    const s = frontend.Shader.Stage.fromOpaque(stage);
    if (s.state) |state| {
        if (state.channels.getControl(*bool, id)) |c| {
            s.allocator.destroy(c);
        }
    }
}

pub fn setup(processor: *Processor) anyerror!void {
    const enabled = try createEnabledControl(processor);

    if (enabled.value_ptr.*) {
        try processor.insertDirective("#pragma debug\n");
    }
}
