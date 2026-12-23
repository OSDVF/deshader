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
pub const Level = enum { err, warn, info, debug, default }; //cannot use std.log.Level because it gets corrupted in options generated file
pub const OutputType = enum { Default, c, IR, BC, None };

custom_library: ?[]const []const u8,
dependencies: bool,
editor: bool,
force_host_libs: bool,
ignore_missing: bool,
include: ?[]const u8,
lib_assert: bool,
lib_debug: bool,
lib_dir: ?[]const u8,
lib_linkage: std.builtin.LinkMode,
linkage: std.builtin.LinkMode,
llvm: bool,
log_intercept: bool,
log_level: Level,
memory_safety: ?u32,
output: OutputType,
sanitize: std.zig.SanitizeC,
sdk: ?[]const u8,
stack_check: bool,
stack_protector: bool,
strip: bool,
system_glew: bool,
system_glfw: bool,
system_glslang: bool,
traces: bool,
triplet: []const u8,
valgrind: bool,
unwind: ?std.builtin.UnwindTables,
