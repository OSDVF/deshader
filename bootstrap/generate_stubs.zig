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
const options = @import("options");

/// Adds a build step which generates the stubs. Returns the run step; call
/// `captureStdOut` on it to obtain the generated file.
pub fn addGenerateStubs(b: *std.Build, short_names: bool) !*std.Build.Step.Run {
    const root_dir = b.root.root_dir.handle;
    const opts = b.addOptions();
    inline for (.{
        .{ "main_source", "src/main.zig" },
        .{ "types_source", "src/declarations/types.zig" },
        .{ "instrumentation_source", "src/declarations/instrumentation.zig" },
        .{ "shaders_source", "src/declarations/shaders.zig" },
    }) |entry| {
        b.dependOnFileContents(b.path(entry[1]));
        opts.addOption([:0]const u8, entry[0], try root_dir.readFileAllocOptions(b.graph.io, entry[1], b.allocator, .unlimited, .of(u8), 0));
    }

    const exe = b.addExecutable(.{
        .name = if (short_names) "deshader-generate-stubs" else "deshader-generate-stubs-long",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bootstrap/generate_stubs.zig"),
            .target = b.graph.host,
            .optimize = .debug,
        }),
    });
    exe.root_module.addOptions("options", opts);
    const run = b.addRunArtifact(exe);
    if (short_names) run.addArg("--short");
    return run;
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    var short_names = false;
    var args = init.minimal.args.iterate();
    _ = args.next(); // executable name
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--short")) short_names = true;
    }

    var stdout_buf: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(init.io, &stdout_buf);
    const stdout: *std.Io.Writer = &stdout_writer.interface;
    try generateStubs(allocator, stdout, short_names);
    try stdout.flush();
}

/// Generates stubs for all function declarations in the main.zig file and writes them to the output file.
///
/// The function takes an allocator and an output file as arguments. It parses the main.zig file using the Zig AST parser,
/// iterates over all root declarations, and for each function declaration, it writes an extern declaration to the output file.
///
/// # Arguments
///
/// - `allocator` : The allocator to use for parsing the main.zig file.
/// - `output` : The output file to write the generated stubs to.
///
/// # Errors
///
/// The function returns an error if there is an issue with parsing the main.zig file or writing to the output file.
pub fn generateStubs(allocator: std.mem.Allocator, output: *std.Io.Writer, short_names: bool) !void {
    const stubs_start = "#STUBS START HERE";
    // Struct decalrations
    inline for (.{
        options.types_source,
        options.instrumentation_source,
        options.shaders_source,
    }) |content| {
        if (std.mem.indexOf(u8, content, stubs_start)) |start| {
            try output.writeAll(content[start + 1 + stubs_start.len ..]);
        } else {
            try output.writeAll(content);
        }
        try output.flush();
    }

    // Function declarations
    var tree = try std.zig.Ast.parse(allocator, options.main_source, .{});
    defer tree.deinit(allocator);

    for (tree.rootDecls()) |rootDecl| {
        switch (tree.nodeTag(rootDecl)) {
            .fn_decl => {
                const proto_node, const body_node = tree.nodeData(rootDecl).node_and_node;
                const protoStart = tree.tokens.get(tree.nodeMainToken(proto_node)).start;
                var protoEnd = tree.tokens.get(tree.nodeMainToken(body_node)).start - 1;
                while (tree.source[protoEnd - 1] == ' ') {
                    protoEnd -= 1;
                }
                if (short_names) {
                    var buffer: [1]std.zig.Ast.Node.Index = undefined;
                    const f = tree.fullFnProto(&buffer, proto_node);
                    const l_paren = tree.tokens.get(f.?.lparen).start;
                    const func_name = tree.source[protoStart..l_paren];

                    if (std.mem.indexOf(u8, tree.source[protoStart - 7 .. protoStart], "export") != null) {
                        try output.writeAll("pub const ");
                        try output.writeAll(&.{std.ascii.toLower(func_name[11])});
                        try output.writeAll(func_name[12..]);
                        try output.writeAll(" = @extern(*const fn ");
                        try output.writeAll(tree.source[l_paren..protoEnd]);
                        try output.writeAll(", .{.name = \"");
                        try output.writeAll(func_name[3..]);
                        try output.writeAll("\" });\n");
                    }
                } else {
                    if (std.mem.indexOf(u8, tree.source[protoStart - 7 .. protoStart], "export") != null) {
                        try output.writeAll("pub extern ");
                        try output.writeAll(tree.source[protoStart..protoEnd]);
                        try output.writeAll(";\n");
                    }
                }
            },
            else => {},
        }
    }
}
