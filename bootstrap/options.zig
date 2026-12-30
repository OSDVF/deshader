// Copyright (C) 2025  Ondřej Sabela
//
// SPDX-License-Identifier: LicenseRef-MITNC-1.1
// Rights-Reserved: TDM reserved under EU 2019/790 Art. 4(3), subject to LICENSE
//
// This file is part of Deshader and is licensed under the
// MIT + No Capture License (MITNC-1.1). See LICENSE.md for details.

const std = @import("std");
/// Log level. cannot use std.log.Level because it gets corrupted in options generated file
pub const Level = enum { debug, default, err, info, warn };
/// Compiler frontend output.
pub const OutputType = enum {
    // zlinter-disable field_naming
    /// LLVM bytecode
    bc,
    /// C
    c_lang,
    /// executable
    default,
    /// LLVM intermediate representation language
    ir,
    /// Compilability check only
    none,
    // zlinter-enable field_naming
};

custom_library: ?[]const []const u8,
dependencies: bool,
editor: bool,
force_host_libs: bool,
ignore_missing: bool,
include: ?[]const u8,
lib_assert: bool,
lib_debug: bool,
lib_dir: ?[]const u8,
lib_linkage: std.lang.LinkMode,
linkage: std.lang.LinkMode,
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
unwind: ?std.lang.UnwindTables,
