// Copyright (C) 2025  Ondřej Sabela
//
// SPDX-License-Identifier: LicenseRef-MITNC-1.1
// Rights-Reserved: TDM reserved under EU 2019/790 Art. 4(3), subject to LICENSE
//
// This file is part of Deshader and is licensed under the
// MIT + No Capture License (MITNC-1.1). See LICENSE.md for details.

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
