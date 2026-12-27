// Copyright (C) 2025  Ondřej Sabela
//
// SPDX-License-Identifier: LicenseRef-MITNC-1.1
// Rights-Reserved: TDM reserved under EU 2019/790 Art. 4(3), subject to LICENSE
//
// This file is part of Deshader and is licensed under the
// MIT + No Capture License (MITNC-1.1). See LICENSE.md for details.

const std = @import("std");
const deshader = @import("deshader_stubs");
const header_gen = @import("header_gen");
const build_options = @import("options");
const Ast = std.zig.Ast;

const Generator = header_gen.HeaderGen(deshader, "deshader", build_options.h_dir);

/// Dispatch the header generator
pub fn main(init: std.process.Init) !void {
    const arena_allocator = init.arena.allocator();
    var gen = Generator.init();

    // Find function argument names
    const allocator = init.gpa;
    defer gen.names.deinit(allocator);
    inline for (.{ build_options.typesPath, build_options.instrumentationPath, build_options.shadersPath }) |file| {
        const content = try std.Io.Dir.cwd().readFileAllocOptions(init.io, file, allocator, .limited(10_000_000), .of(u8), 0);
        defer allocator.free(content);
        var ast = try Ast.parse(allocator, content, .{});
        defer ast.deinit(allocator);

        for (ast.rootDecls()) |decl| {
            var params: [2]Ast.Node.Index = undefined;
            if (ast.fullFnProto(params[0..1], decl)) |proto| {
                // Process global function declarations
                if (proto.name_token) |n| try findFunctionArguments(
                    &ast,
                    proto,
                    try arena_allocator.dupe(u8, ast.tokenSlice(n)),
                    &gen,
                    .{ .allocator = allocator, .arena_allocator = arena_allocator },
                );
            } else if (ast.fullVarDecl(decl)) |v| {
                // Process declaration of function pointers in structs
                const init_node = v.ast.init_node.unwrap() orelse continue;
                if (ast.fullContainerDecl(&params, init_node)) |c| {
                    for (c.ast.members) |m| {
                        if (ast.fullContainerField(m)) |f| {
                            const type_expr0 = f.ast.type_expr.unwrap() orelse continue;
                            const type_expr = switch (ast.nodeTag(type_expr0)) {
                                .optional_type => ast.nodeData(type_expr0).node,
                                else => type_expr0,
                            };
                            if (ast.fullPtrType(type_expr)) |ptr| {
                                if (ast.fullFnProto(params[0..1], ptr.ast.child_type)) |p| {
                                    try findFunctionArguments(
                                        &ast,
                                        p,
                                        try std.mem.join(arena_allocator, ".", &.{
                                            ast.tokenSlice(v.ast.mut_token + 1),
                                            ast.tokenSlice(f.ast.main_token),
                                        }),
                                        &gen,
                                        .{ .allocator = allocator, .arena_allocator = arena_allocator },
                                    );
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    gen.exec(init.io, header_gen.C_Generator(.C));
    gen.exec(init.io, header_gen.C_Generator(.Cpp));
}

fn findFunctionArguments(
    ast: *const Ast,
    proto: Ast.full.FnProto,
    fn_name: []const u8,
    gen: *Generator,
    options: struct { allocator: std.mem.Allocator, arena_allocator: std.mem.Allocator },
) !void {
    const allocator = options.allocator;
    const arena_allocator = options.arena_allocator;
    var param_names = std.ArrayListUnmanaged([]const u8).empty;
    defer param_names.deinit(arena_allocator);
    // iterate through the parameters
    var it = proto.iterate(ast);
    while (it.next()) |param| {
        if (param.name_token) |name| {
            try param_names.append(arena_allocator, try arena_allocator.dupe(u8, ast.tokenSlice(name)));
        }
    }
    try gen.names.put(allocator, fn_name, try param_names.toOwnedSlice(arena_allocator));
}
