// Copyright (C) 2025  Ondřej Sabela
//
// SPDX-License-Identifier: LicenseRef-MITNC-1.1
// Rights-Reserved: TDM reserved under EU 2019/790 Art. 4(3), subject to LICENSE
//
// This file is part of Deshader and is licensed under the
// MIT + No Capture License (MITNC-1.1). See LICENSE.md for details.

//! Pivot thread selector Instrument Processor.
//!
//! When `frontend.single_thread_mode` is enabled, the pivot thread is the only thread that reports debugging data.
//! Otherwise, all threads output data, but the pivot thread is a flag for which thread is currently selected in the UI.
//! Thread selector uniform is specific for each stage and its value is offset by 1 (for deselecting the whole stage with 0).

const decls = @import("../../declarations.zig");
const Processor = @import("../processor.zig");

const ZString = [:0]const u8;

pub const id: Processor.Instrument.ID = 0x1000;

/// Each stage has its own thread selector (just for maintaining user selection state persistence per state).
/// Offset by 1 (for deselecting the whole stage with 0).
const thread_selector_name = Processor.templates.prefix ++ "pivot_thread";

/// Name of the uniform that informs shader about the pivot thread and also the selected stage. (0 means deselected).
/// (De)selecting stages is useful for ensuring that outputs from different stages will not be overwritten.
///
/// NOTE: Add 1 to `Processor.templates.linear_thread_id` when comparing with the thread selector value.
pub fn selector(stage: decls.shaders.StageType) ZString {
    return switch (stage) { // convert runtime value to comptime string
        inline else => |s| comptime thread_selector_name ++ "_" ++ s.toString(),
    };
}

pub fn setup(processor: *Processor) anyerror!void {
    try processor.insertUniform(try processor.print("uniform uint {s};\n", .{selector(processor.config.stage_type)}));
}
