// Copyright (C) 2025  Ondřej Sabela
//
// SPDX-License-Identifier: LicenseRef-MITNC-1.1
// Rights-Reserved: TDM reserved under EU 2019/790 Art. 4(3), subject to LICENSE
//
// This file is part of Deshader and is licensed under the
// MIT + No Capture License (MITNC-1.1). See LICENSE.md for details.

// TODO propagate outputs from interfaces

//! Instrument Processors implementation. They are backend agnostic. See [`backends/gl_instruments.zig`](#deshader.backends.gl_instruments) for
//! the implmentation of Instrument Clients for OpenGL backend.

// zlinter-disable require_doc_comments
pub const Log = @import("instruments/log.zig");
pub const PivotThread = @import("instruments/pivot_thread.zig");
pub const PragmaDebug = @import("instruments/pragma_debug.zig");
pub const StackTrace = @import("instruments/stack_trace.zig");
pub const Step = @import("instruments/step.zig");
pub const Variables = @import("instruments/variables.zig");

pub const NormalizeArrays = struct {
    // TODO should preprocess the code so all array declarations have the dimensions next to the type instead of the variable name
};
