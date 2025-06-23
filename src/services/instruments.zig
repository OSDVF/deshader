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

// TODO propagate outputs from interfaces

//! Instrument Processors implementation. They are backend agnostic. See [`backends/gl_instruments.zig`](#deshader.backends.gl_instruments) for
//! the implmentation of Instrument Clients for OpenGL backend.

pub const Log = @import("instruments/log.zig");
pub const PivotThread = @import("instruments/pivot_thread.zig");
pub const PragmaDebug = @import("instruments/pragma_debug.zig");
pub const StackTrace = @import("instruments/stack_trace.zig");
pub const Step = @import("instruments/step.zig");
pub const Variables = @import("instruments/variables.zig");

pub const NormalizeArrays = struct {
    // TODO should preprocess the code so all array declarations have the dimensions next to the type instead of the variable name
};
