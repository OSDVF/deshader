// Copyright (C) 2025  Ondřej Sabela
//
// SPDX-License-Identifier: LicenseRef-MITNC-1.1
// Rights-Reserved: TDM reserved under EU 2019/790 Art. 4(3), subject to LICENSE
//
// This file is part of Deshader and is licensed under the
// MIT + No Capture License (MITNC-1.1). See LICENSE.md for details.

//! # Deshader GLSL Instrumentation
//! The instrumentation process consists of several intercomunicting "layers":
//!
//! - Shader Processor (this file)
//! - Runtime Frontend (`shaders`)
//! - Runtime Backend ([`backend/gl.zig`](../backends/gl.zig))
//! ## Processor
//! Provides `instruments` a mechanism for definition of `Inserts`, `OutputStorage`s, control and response variables.

// zlinter-disable no_literal_args - this file is heavily WIP so the rules are kind of relaxed
// zlinter-disable no_unused
// zlinter-disable no_comment_out_code
// zlinter-disable require_doc_comment
const std = @import("std");
const builtin = @import("builtin");
const common = @import("common");
const analyzer = @import("glsl_analyzer");
const decls = @import("../declarations.zig");
const Frontend = @import("frontend.zig");
const log = common.log;
const sema = @import("sema.zig");

const String = []const u8;
const ZString = [:0]const u8;
// TODO this sould be a hashmap keyed by NodeIds, also with tracking of source variables
const CompoundResult = sema.Symbol.Content;

pub const NodeId = u32;

pub const Error = error{
    InvalidTree,
    OutOfStorage,
    NoArguments,
    /// Type resolution failed for expression that requires it
    Resolution,
};
pub const Parsed = struct {
    arena_state: std.heap.ArenaAllocator.State,
    tree: analyzer.parse.Tree,
    ignored: []const analyzer.parse.Token,
    diagnostics: []const analyzer.parse.Diagnostic,

    /// Maps function names to the list of their calls sorted ascending by position in the code
    calls: std.StringHashMapUnmanaged(std.array_hash_map.Auto(NodeId, void)),
    /// GLSL version
    version: u16,
    /// Is this an OpenGL ES shader?
    es: bool,
    last_directive_end: usize,

    // List of enabled extensions
    extensions: []const []const u8,

    pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
        self.arena_state.promote(allocator).deinit();
    }

    pub fn parseSource(
        allocator: std.mem.Allocator,
        text: []const u8,
    ) (std.fmt.ParseIntError || std.mem.Allocator.Error || analyzer.parse.Parser.Error)!@This() {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const arena_allocator = arena.allocator();

        var diagnostics: std.ArrayList(analyzer.parse.Diagnostic) = .empty;
        errdefer diagnostics.deinit(arena_allocator);

        var ignored: std.ArrayList(analyzer.parse.Token) = .empty;
        errdefer ignored.deinit(arena_allocator);

        var calls = std.StringHashMapUnmanaged(std.array_hash_map.Auto(NodeId, void)).empty;
        errdefer {
            var it = calls.valueIterator();
            while (it.next()) |v| {
                v.deinit(arena_allocator);
            }
            calls.deinit(arena_allocator);
        }

        const tree = try analyzer.parse.parse(arena_allocator, text, .{
            .ignored = &ignored,
            .diagnostics = &diagnostics,
            .calls = &calls,
        });

        var extensions: std.ArrayList([]const u8) = .empty;
        errdefer extensions.deinit(arena_allocator);

        var version: u16 = 0;
        var es = false;
        var last_directive: usize = 0;

        for (ignored.items) |token| {
            const line = text[token.start..token.end];
            switch (analyzer.parse.parsePreprocessorDirective(line) orelse continue) {
                .extension => |extension| {
                    const name = extension.name;
                    try extensions.append(arena_allocator, line[name.start..name.end]);

                    if (token.end > last_directive) {
                        last_directive = token.end;
                    }
                },
                .version => |version_token| {
                    var version_parts = std.mem.splitAny(u8, line[version_token.number.start..version_token.number.end], " \t");
                    if (version_parts.next()) |version_part| {
                        version = try std.fmt.parseInt(u16, version_part, 10);
                    }
                    if (version_parts.next()) |version_part| {
                        if (std.mem.eql(u8, version_part, "es")) {
                            es = true;
                        }
                    }
                    if (token.end > last_directive) {
                        last_directive = token.end;
                    }
                },
                else => continue,
            }
        }

        return .{
            .arena_state = arena.state,
            .tree = tree,
            .ignored = tree.ignored(),
            .diagnostics = diagnostics.items,
            .extensions = extensions.items,
            .calls = calls,
            .version = version,
            .es = es,
            .last_directive_end = last_directive,
        };
    }
};

// TODO remove this and use InstrumentProcessor from decls instead
/// Payload of function prototypes for manipulating the shader code
pub const Instrument = struct {
    pub const ID = u64;
    id: ID,
    // named nodeType in the thesis
    tag: ?analyzer.parse.Tag,
    /// An array of IDs of instruments that should have their `instrument` method called before this one
    dependencies: ?[]const ID,

    collect: ?*const fn () void, //TODO
    constructors: ?*const fn (processor: *Processor, main: NodeId) anyerror!void,
    deinitProgram: ?*const fn (program: *decls.instrumentation.Program) anyerror!void,
    deinitStage: ?*const fn (stage: *decls.types.Stage) anyerror!void,
    instrument: ?*const fn (
        processor: *Processor,
        node: NodeId,
        result: ?*const decls.instrumentation.Expression,
        context: *TraverseContext,
    ) anyerror!void,
    preprocess: ?*const fn (processor: *Processor, source_parts: []*Frontend.Shader.SourcePart, result: *std.ArrayList(u8)) anyerror!void,
    /// Called when a new instrumentation is created for a program that has been already instrumented
    renewProgram: ?*const fn (state: *decls.instrumentation.Program) anyerror!void,
    /// Called when a new instrumentation is created for a stage that has been already instrumented
    renewStage: ?*const fn (state: *decls.types.Stage) anyerror!void,
    setup: ?*const fn (processor: *Processor) anyerror!void,
    /// Runs after the end of tree traversal. Can be used to destroy scratch variables
    finally: ?*const fn (processor: *Processor) anyerror!void,
};

// TODO create Channels mixin
/// Physically are the channels always stored in one of program's stage's `StageChannels` and thes maps inside this struct contains references only.
pub const ProgramChannels = struct {
    out: std.array_hash_map.Auto(u64, *Processor.OutputStorage) = .empty,
    controls: std.array_hash_map.Auto(u64, *anyopaque) = .empty,
    responses: std.array_hash_map.Auto(u64, *anyopaque) = .empty,

    pub fn getControl(self: @This(), T: type, id: u64) ?T {
        return if (self.controls.get(id)) |p| @ptrCast(@alignCast(p)) else null;
    }

    pub fn getResponse(self: @This(), T: type, id: u64) ?T {
        return if (self.responses.get(id)) |p| @ptrCast(@alignCast(p)) else null;
    }

    pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
        self.out.deinit(allocator);
        self.controls.deinit(allocator);
        self.responses.deinit(allocator);
    }

    pub fn renew(self: *@This()) void {
        self.out.clearRetainingCapacity();
    }
};

/// Output channels and control variables that can be modified by the platform specific (backend) code (e.g. to set the selected thread location).
/// `out` variables are flushed every time a new instrumentation is created. `controls` and `responses` survive every re-instrumentation and are
/// flushed only when the source code is modified externally. Backend should also deinit all readbacks when a re-instrumentation is performed.
pub const StageChannels = struct {
    /// Filled with storages created by the individual instruments
    /// Do not access this from instruments directly. Use `Processor.outChannel` instead.
    out: std.array_hash_map.Auto(u64, *OutputStorage) = .empty,
    /// Filled with control variables created by the individual instruments (e.g. desired step). Will survive re-instrumentation.
    controls: std.array_hash_map.Auto(u64, *anyopaque) = .empty,
    /// Provided for storing `result` variables from the platform backend instrument clients (e.g. reached step). Will survive re-instrumentation.
    responses: std.array_hash_map.Auto(u64, *anyopaque) = .empty,

    diagnostics: std.ArrayList(struct {
        d: analyzer.parse.Diagnostic,
        free: bool = false,
    }) = .empty,

    pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
        for (self.out.values()) |v| {
            allocator.destroy(v);
        }
        self.out.deinit(allocator);
        self.responses.deinit(allocator);
        self.controls.deinit(allocator);
        for (self.diagnostics.items) |d| {
            if (d.free) {
                allocator.free(d.d.message);
            }
        }
        self.diagnostics.deinit(allocator);
    }

    pub fn getOrCreateControl(self: *@This(), allocator: std.mem.Allocator, T: type, id: u64, default_value: T) !*T {
        return if (self.controls.get(id)) |p| @ptrCast(@alignCast(p)) else blk: {
            const p = try self.allocator.create(T);
            p.* = default_value;
            try self.controls.put(allocator, id, p);
            break :blk p;
        };
    }

    pub fn getControl(self: @This(), T: type, id: u64) ?T {
        return if (self.controls.get(id)) |p| @ptrCast(@alignCast(p)) else null;
    }

    pub fn getResponse(self: @This(), T: type, id: u64) ?T {
        return if (self.responses.get(id)) |p| @ptrCast(@alignCast(p)) else null;
    }

    pub fn renew(self: *@This(), allocator: std.mem.Allocator) void {
        for (self.out.values()) |v| {
            allocator.destroy(v);
        }
        self.out.clearRetainingCapacity();
        self.diagnostics.clearRetainingCapacity();
    }
};

pub const StageOrder = struct {
    index: usize,
    total: usize,

    pub fn first(self: @This()) bool {
        return self.index == 0;
    }

    pub fn last(self: @This()) bool {
        return self.index == self.total - 1;
    }
};

pub const Processor = @This();
pub const Config = struct {
    pub const Capabilities = struct {
        buffers: bool,
        /// Supports #include directives (ARB_shading_language_include, GOOGL_include_directive)
        include: bool,
        /// Not really a support flag, but an option for the preprocessor to not include any source file multiple times.
        all_once: bool,

        // zlinter-disable-next-liine field_naming - Names are shorter than 3 chars because md is markdown
        pub const Format = enum { json, md };

        pub fn formatMd(self: @This(), writer: *std.Io.Writer) std.Io.Writer.Error!void {
            // Markdown table
            try writer.writeAll(
                \\ ## Support table for this context
                \\| Feature | Supported |
                \\| ------- | --------- |
            );
            inline for (@typeInfo(@This()).@"struct".field_names) |field_name| {
                const supported = @field(self, field_name);
                try writer.print(
                    \\|{s: ^9}| {s: ^11} |
                    \\
                , .{
                    field_name,
                    if (supported) "Yes" else "No",
                });
            }
        }

        pub fn formatJson(self: @This(), writer: *std.Io.Writer) std.Io.Writer.Error!void {
            std.json.Stringify.value(self, .{ .whitespace = .indent_tab }, writer) catch return error.WriteFailed;
        }
    };

    /// This allocator will be used for allocating all the output channels, controls and responses. So it should not be a temporary arena allocator.
    allocator: std.mem.Allocator,
    spec: analyzer.Spec,
    source: String,
    support: Capabilities,
    /// Turn of deducing supported features from the declared GLSL source code version and extensions
    force_support: bool,
    group_dim: []const usize,
    groups_count: ?[]const usize,
    /// Program-wide channels, shared between all shader stages. The out channels should be only Buffers
    program: *ProgramChannels,
    instruments_any: []const Instrument,
    instruments_scoped: std.EnumMap(analyzer.parse.Tag, std.ArrayList(Instrument)),
    max_buffers: usize,
    max_interface: usize,
    stage_type: decls.shaders.StageType,
    /// TODO currently unused logic
    selected: bool,
    single_thread_mode: bool,
    stage: *StageChannels,
    stage_order: StageOrder,
    /// Program-wide
    uniform_locations: *std.ArrayList(String), //will be filled by the instrumentation routine
    /// Program-wide
    uniform_names: *std.StringHashMapUnmanaged(usize), //inverse to uniform_locations
    /// Program-wide
    used_buffers: *std.ArrayList(usize),
    /// Stage-specific
    used_interface: *std.ArrayList(usize), //TODO should be populated based on GLSL reflection
};

config: Config,

//
// Working variables
//
threads_total: usize = 1, // Product of all threads dimesions sizes
/// Dimensions of the output buffer (vertex count / screen resolution / global threads count)
// zlinter-disable-next-line no_unsafe_undefined - assigned in setup()
threads: []usize = undefined,

/// Offset of the last #extension or #version directive (if any was found)
after_directives: usize = 0,
// zlinter-disable-next-line no_unsafe_undefined - assigned in setup()
arena: std.heap.ArenaAllocator = undefined,
/// Node IDs of function declarations mapped by the function names. It will contain only declarations that have full body.
functions: std.StringHashMapUnmanaged(NodeId) = .empty,
/// Position of the last output interface declaration in source code
last_interface_decl: usize = 0,
last_interface_node: NodeId = 0,
/// layout(location = X) out ...
last_interface_location: usize = 0,
/// Position of the last uniform declaration in source code
last_uniform_decl: usize = 0,
uses_dual_source_blend: bool = false,
vulkan: bool = false,
// zlinter-disable-next-line no_unsafe_undefined - assigned in setup()
parsed: Parsed = undefined,
// zlinter-disable-next-line no_unsafe_undefined - assigned in setup()
rand: std.Random.DefaultPrng = undefined,
scratch: std.array_hash_map.Auto(Instrument.ID, *anyopaque) = .empty,

/// Maps offsets in file to the inserted instrumented code fragments (sorted)
/// Both the key and the value are stored as Treap's Key (a bit confusing)
inserts: Inserts = .{}, // Will be inserted many times but iterated only once at applyTo

/// These strings can be used inside Instruments to maintain a consistent naming scheme.
pub const templates = struct {
    /// Used to filter out the variables that are added by deshader when querying program outputs
    pub const prefix = "deshader_";
    pub const cursor = "cursor";
    pub const temp = prefix ++ "temp";
    pub const local_thread_counts = prefix ++ "threads";
    /// Provided as a identifier of the constant that holds the current thread number in linear one-dimensional space
    pub const linear_thread_id = prefix ++ "linear_id";
    pub const wg_size = Processor.templates.prefix ++ "workgroup_size";
};

const echo_diagnostics = builtin.optimize == .debug;

pub fn deinit(self: *@This()) void {
    self.config.allocator.free(self.threads);
    self.inserts.deinit(self.config.allocator);
    self.scratch.deinit(self.config.allocator);
    self.functions.deinit(self.config.allocator);
    self.arena.deinit();
}

fn findDirectParent(tag: analyzer.parse.Tag, tree: analyzer.parse.Tree, node: NodeId, Extractor: type) ?Extractor {
    const parent = tree.parent(node) orelse return null;
    if (tree.tag(parent) == tag) {
        return Extractor.extract(tree, parent);
    }
    return null;
}

/// Traverse the tree up and find a node with a specific tag
pub fn findIndirectParent(tree: analyzer.parse.Tree, node: Processor.NodeId, needle: std.EnumSet(analyzer.parse.Tag)) ?Processor.NodeId {
    var current = node;
    var t = tree.tag(current);
    while (t != .file) : ({
        if (tree.parent(current)) |p| current = p else return null;
        t = tree.tag(current);
    }) {
        if (needle.contains(t)) return current;
    }
    return null;
}

/// Should be run on semi-initialized `Output` (only fields with no default values need to be initialized)
pub fn setup(self: *@This()) !void {
    // TODO explicit uniform locations
    self.arena = std.heap.ArenaAllocator.init(self.config.allocator);
    self.rand = std.Random.DefaultPrng.init(@intCast(std.Io.Clock.real.now(common.io).toSeconds()));
    self.inserts.init(self.config.allocator);

    self.parsed = try Parsed.parseSource(self.config.allocator, self.config.source);
    defer self.parsed.deinit(self.config.allocator);
    const tree = self.parsed.tree;
    const source = self.config.source;

    var functions = sema.Scope.Functions.empty;
    defer {
        var it = functions.valueIterator();
        while (it.next()) |v| {
            v.deinit(self.config.allocator);
        }
        functions.deinit(self.config.allocator);
    }
    var root_scope = sema.Scope{
        .functions = &functions,
    };
    defer root_scope.deinit(self.config.allocator);

    var root_ctx = TraverseContext{
        .block = tree.root,
        .function = null,
        .inserts = &self.inserts,
        .scope = &root_scope,
        .statement = null,
    };
    if (!self.config.force_support) {
        if ((self.parsed.version != 0 and self.parsed.version < 400) or (self.parsed.es and self.parsed.version < 310)) {
            self.config.support.buffers = false; // the extension is not supported in older GLSL
        }
    }
    self.after_directives = self.parsed.last_directive_end + 1; // assume there is a line break (it really should because it is a directive)
    // initialize the "last X" to the location after directives (or they would be 0)
    self.last_interface_decl = self.after_directives;
    self.last_uniform_decl = self.after_directives;

    if (self.config.groups_count) |group_count| {
        std.debug.assert(group_count.len == self.config.group_dim.len);

        self.threads = try self.config.allocator.alloc(usize, group_count.len);
        for (self.config.group_dim, group_count, self.threads) |dim, count, *thread| {
            thread.* = dim * count;
        }
    } else {
        self.threads = try self.config.allocator.dupe(usize, self.config.group_dim);
    }
    errdefer self.config.allocator.free(self.threads);
    for (self.threads) |thread| {
        self.threads_total *= thread;
    }

    try self.declareThreadId();

    // Pre-pass to collect all the functions and resolve some shader characteristics
    // Iterate through top-level declarations
    // Traverse the tree top-down

    // main function body
    var main_node: NodeId = 0;

    if (tree.nodes.len > 1) { // not only the `file` node
        const children = tree.children(tree.root);
        for (children.start..children.end) |n| {
            const node: NodeId = @intCast(n);
            const tag = tree.tag(node);
            switch (tag) {
                .block_declaration => {
                    const decl = analyzer.syntax.BlockDeclaration.tryExtract(tree, node) orelse return Error.InvalidTree;
                    const name = try self.extractNodeTextForce(decl, .specifier);
                    const t = try root_scope.getOrPutType(self.config.allocator, name);

                    if (self.extract(decl, .variable)) |variable| {
                        // The fields scoped inside the block
                        const var_node = variable.node;
                        const var_node_text = tree.nodeSpan(var_node).text(source);
                        var content = try self.resolveNode(var_node, &root_ctx, false) orelse //return Error.Resolution;
                            sema.Symbol.Content{ .type = .{ .basic = sema.types.float } };

                        switch (content.type) {
                            .array => |*array| {
                                array.base = name;
                            },
                            .basic => |*basic| {
                                basic.* = name;
                            },
                        }

                        try root_scope.fillVariable(self.config.allocator, var_node_text, content);
                    }

                    if (self.extract(decl, .fields)) |fields| {
                        var it = fields.iterator();
                        while (it.next(tree)) |field| {
                            const field_spec = try self.resolveNode(try self.extractNodeForce(field, .specifier), &root_ctx, false) orelse
                                //return Error.Resolution;
                                sema.Symbol.Content{ .type = .{ .basic = sema.types.float } };

                            const field_vars = self.extract(field, .variables) orelse return Error.InvalidTree;
                            var it2 = field_vars.iterator();
                            while (it2.next(tree)) |variable| {
                                const var_name = try self.extractNodeTextForce(variable, .name);
                                try t.put(self.config.allocator, var_name, field_spec.type);
                            }
                        }
                    }
                },

                .function_declaration => {
                    const decl = analyzer.syntax.FunctionDeclaration.tryExtract(tree, node) orelse return Error.InvalidTree;
                    const name = decl.get(.identifier, tree).?.text(source, tree);
                    const block = decl.get(.block, tree);

                    if (block) |_| {
                        try self.functions.put(self.config.allocator, name, node);
                    }

                    const p = decl.get(.parameters, tree);
                    const parameter_types_list =
                        if (p) |parameters| try self.extractParameters(parameters) else &.{};

                    try functions.put(self.config.allocator, .{
                        .name = name,
                        .parameters = parameter_types_list,
                    }, sema.Symbol{
                        .name = name,
                        .content = try self.resolveNode(try self.extractNodeForce(decl, .specifier), &root_ctx, false) orelse
                            //return Error.Resolution,
                            sema.Symbol.Content{ .type = .{ .basic = sema.types.float } },
                    });

                    if (std.mem.eql(u8, name, "main")) if (block) |b| {
                        main_node = b.node; // save the main function body node for the "constructors" phase
                    };
                },
                .declaration => {
                    if (analyzer.syntax.ExternalDeclaration.tryExtract(tree, node)) |decl| {
                        const span = tree.nodeSpan(node);
                        if (span.start >= span.end) continue;

                        log.debug("Top level declaration: {s}", .{span.text(source)});
                        var location: ?usize = null;
                        if (switch (decl) {
                            .variable => |v| v.get(.qualifiers, tree),
                            .block => |b| b.get(.qualifiers, tree),
                            else => null,
                        }) |qualifiers| {
                            var it = qualifiers.iterator(); // keyword_in, keyword_out, layout_qualifier
                            while (it.next(tree)) |qualifier| {
                                switch (qualifier) {
                                    .layout => |layout| {
                                        if (self.config.stage_type.isFragment()) { // search for index = x => dual source blending is enabled
                                            const l_qualifiers = layout.get(.layout_qualifiers, tree) orelse continue;
                                            var q_it = l_qualifiers.iterator();
                                            while (q_it.next(tree)) |q| {
                                                switch (q) {
                                                    .assignment => |assignment| {
                                                        // keyword_layout, (, assignment, )
                                                        const identifier = assignment.get(.identifier, tree) orelse continue;
                                                        // identifier, =, number
                                                        const IdentifierType = enum {
                                                            index,
                                                            location,
                                                        };
                                                        const i_t = std.meta.stringToEnum(IdentifierType, identifier.text(source, tree));
                                                        if (i_t) |i_t_val| {
                                                            switch (i_t_val) {
                                                                .index => {
                                                                    self.uses_dual_source_blend = true;
                                                                },
                                                                .location => {
                                                                    location = std.fmt.parseInt(
                                                                        usize,
                                                                        tree.nodeSpan(assignment.get(.value, tree).?.node).text(source),
                                                                        0,
                                                                    ) catch location;
                                                                },
                                                            }
                                                        }
                                                    },
                                                    .other => |other| {
                                                        if (std.mem.eql(u8, tree.nodeSpan(other.getNode()).text(source), "local_size_variable")) {
                                                            for (self.parsed.ignored) |i| {
                                                                if (std.mem.find(
                                                                    u8,
                                                                    i.text(self.config.source),
                                                                    "ARB_compute_variable_group_size",
                                                                ) != null) {
                                                                    // TODO more precise check
                                                                    log.debug("Found generic size compute shader", .{});
                                                                    break;
                                                                }
                                                            }
                                                        }
                                                    },
                                                }
                                            }
                                        }
                                    },
                                    .storage => |storage_q| {
                                        switch (storage_q) {
                                            .in, .out => {
                                                if (span.end >= self.last_interface_decl) {
                                                    self.last_interface_node = @intCast(node);
                                                    self.last_interface_decl = span.end;
                                                }
                                            },
                                            .uniform => {
                                                self.last_uniform_decl = @max(self.last_uniform_decl, span.end);
                                            },
                                            else => {},
                                        }
                                    },
                                    else => {},
                                }
                            }
                        }
                        if (self.last_interface_node == node) {
                            // TODO implicit locations, TODO glBindFragDataLocation
                            self.last_interface_location = location orelse (self.last_interface_location + 1);
                        }
                    }
                },
                else => {},
            }
        }
    }

    if (main_node == 0) return Error.InvalidTree;

    // Run the setup phase of the instruments
    try self.runAllInstrumentsPhase(tree.root, "setup", .{self});

    // Run the constructors phase of the instruments
    try self.runAllInstrumentsPhase(main_node, "constructors", .{ self, main_node });

    if (self.config.support.buffers and (self.parsed.version >= 310 or self.config.force_support)) {
        try self.insertHead(" #extension GL_ARB_shader_storage_buffer_object : require\n", self.after_directives);
        // To support SSBOs as instrumentation output channels
    }

    // Start the instrumentation by processing the root node
    _ = try self.processNode(tree.root, &root_ctx, true);

    //const result = try self.config.allocator.alloc([]const analyzer.lsp.Position, stops.items.len);
    //for (result, stops.items) |*target, src| {
    //    target.* = try self.config.allocator.dupe(analyzer.lsp.Position, src.items);
    //}
    //self.config.stages.steps = result;
    // Run the finally phase of the instruments
    try self.runAllInstrumentsPhase(tree.root, "finally", .{self});
}

fn runAllInstrumentsPhase(self: *@This(), node: NodeId, comptime func: String, args: anytype) !void {
    for (self.config.instruments_any) |instrument| {
        if (@field(instrument, func)) |f| {
            @call(.auto, f, args) catch |err| {
                try self.addDiagnostic(err, @src(), self.parsed.tree.nodeSpan(node), @errorReturnTrace());
            };
        }
    }

    var it = self.config.instruments_scoped.iterator();
    while (it.next()) |instruments| {
        for (instruments.value.items) |instrument| {
            if (@field(instrument, func)) |f| {
                @call(.auto, f, args) catch |err| {
                    try self.addDiagnostic(err, @src(), self.parsed.tree.nodeSpan(node), @errorReturnTrace());
                };
            }
        }
    }
}

/// TODO add special deshader variables to documentation
pub fn declareThreadId(self: *@This()) !void {
    // Initialize the global thread id
    switch (self.config.stage_type) {
        .gl_fragment, .vk_fragment => {
            try self.insertHead(
                try self.print(
                    "const uvec2 " ++ templates.local_thread_counts ++ "= uvec2({d}, {d});\n" ++
                        "uint " ++ templates.linear_thread_id ++ " = uint(gl_FragCoord.y) * " ++ templates.local_thread_counts ++
                        ".x + uint(gl_FragCoord.x);\n",
                    .{ self.threads[0], self.threads[1] },
                ),
                self.after_directives,
            );
        },
        .gl_vertex => {
            try self.insertHead(
                "uint " ++ templates.linear_thread_id ++ " = gl_VertexID;\n",
                self.after_directives,
            );
        },
        .vk_vertex => {
            try self.insertHead(
                "uint " ++ templates.linear_thread_id ++ " = gl_VertexIndex;\n",
                self.after_directives,
            );
        },
        .gl_geometry => {
            try self.insertHead(try self.print(
                "const uint " ++ templates.local_thread_counts ++ "= {d};\n" ++
                    "uint " ++ templates.linear_thread_id ++ "= gl_PrimitiveIDIn * " ++ templates.local_thread_counts ++ " + gl_InvocationID;\n",
                .{self.threads[0]},
            ), self.after_directives);
        },
        .gl_tess_evaluation => {
            try self.insertHead(try self.print(
                "ivec2 " ++ templates.local_thread_counts ++ "= ivec2(gl_TessCoord.xy * float({d}-1) + 0.5);\n" ++
                    "uint " ++ templates.linear_thread_id ++ " =" ++ templates.local_thread_counts ++ ".y * {d} + " ++
                    templates.local_thread_counts ++ ".x;\n",
                .{ self.threads[0], self.threads[0] },
            ), self.after_directives);
        },
        .gl_mesh, .gl_task, .gl_compute => {
            try self.insertHead(
                try self.print("uint " ++ templates.linear_thread_id ++
                    "= gl_GlobalInvocationID.z * gl_NumWorkGroups.x * gl_NumWorkGroups.y * " ++ templates.wg_size ++
                    " + gl_GlobalInvocationID.y * gl_NumWorkGroups.x * " ++ templates.wg_size ++ " + gl_GlobalInvocationID.x);\n", .{}),
                self.after_directives,
            );
            if (self.parsed.version < 430) {
                try self.insertHead(
                    try self.print(
                        "const uvec3 " ++ templates.wg_size ++ "= uvec3({d},{d},{d});\n",
                        .{ self.config.group_dim[0], self.config.group_dim[1], self.config.group_dim[2] },
                    ),
                    self.after_directives,
                );
            } else {
                try self.insertHead(
                    "uvec3 " ++ templates.wg_size ++ "= gl_WorkGroupSize;\n",
                    self.after_directives,
                );
            }
        },
        else => {},
    }
}

const StoragePreference = enum { buffer, interface, prefer_buffer, prefer_interface };

/// Creates a storage slot description for the stage's output interface (XFB / FB) (or program-wide for buffers), and also adds it to result channel
/// collection. If the result channel is a buffer and the program already has a buffer with the same `id`, the existing buffer will be **reused**.
/// If the shader is not the last stage in the program, the output from the interface should be also propagated to the subsequent stages.
///
/// The caller must keep in mind that this function doesn't "just" create some output storage, but that the storage can be program- or stage- wide and
/// could end up being shared with other stages. (So some branching on these circumstances may be necessary - for example creating another storage
/// with a different `id` if there is need to have it per-stage)
///
/// `format`, `fit_into_component` and `component` are used only for interface storages.
// zlinter-disable-next-line max_positional_args
pub fn addStorage(
    self: *@This(),
    id: u64,
    preference: StoragePreference,
    format: OutputStorage.Location.Format,
    fit_into_component: ?OutputStorage.Location,
    component: ?usize,
) !*OutputStorage {
    const value = try switch (preference) {
        .buffer => if (self.config.program.out.get(id)) |existing| return existing else OutputStorage.nextBuffer(&self.config),
        .prefer_buffer => if (self.config.program.out.get(id)) |existing|
            return existing
        else
            OutputStorage.nextPreferBuffer(&self.config, format, fit_into_component, component),

        .interface => OutputStorage.nextInterface(&self.config, format, fit_into_component, component),
        .prefer_interface => OutputStorage.nextInterface(&self.config, format, fit_into_component, component) catch
            if (self.config.program.out.get(id)) |existing| return existing else OutputStorage.nextBuffer(&self.config),
    };

    const result: *OutputStorage = switch (value.location) {
        .interface => blk: {
            const local = try self.config.stage.out.getOrPut(self.config.allocator, id);
            local.value_ptr.* = try self.config.allocator.create(OutputStorage);
            std.debug.assert(!local.found_existing);
            break :blk local.value_ptr.*;
        },
        .buffer => blk: {
            const global = try self.config.program.out.getOrPut(self.config.allocator, id);
            if (!global.found_existing) {
                const local = try self.config.stage.out.getOrPut(self.config.allocator, id);
                global.value_ptr.* = try self.config.allocator.create(OutputStorage);
                local.value_ptr.* = global.value_ptr.*;
            }
            // THE STORAGE IS REUSED WHEN EXISTING
            break :blk global.value_ptr.*;
        },
    };
    result.* = value;
    return result;
}

pub fn VarResult(T: type) type {
    return struct {
        found_existing: bool,
        value_ptr: *T,
    };
}

// zlinter-disable-next-line max_positional_args
fn varImpl(
    self: *@This(),
    id: u64,
    T: type,
    default: ?T,
    source: *std.array_hash_map.Auto(u64, *anyopaque),
    program_source: ?*std.array_hash_map.Auto(u64, *anyopaque),
) !VarResult(T) {
    if (program_source) |ps| {
        const global = try ps.getOrPut(self.config.allocator, id);
        if (!global.found_existing) {
            const local = try source.getOrPut(self.config.allocator, id);
            local.value_ptr.* = @ptrCast(try self.config.allocator.create(T));
            global.value_ptr.* = local.value_ptr.*;
            if (default) |d| {
                @as(*T, @ptrCast(@alignCast(local.value_ptr.*))).* = d;
            }
        }
        return VarResult(T){
            .found_existing = global.found_existing,
            .value_ptr = @ptrCast(@alignCast(global.value_ptr.*)),
        };
    } else {
        const local = try source.getOrPut(self.config.allocator, id);
        if (!local.found_existing) {
            local.value_ptr.* = @ptrCast(try self.config.allocator.create(T));
            if (default) |d| {
                @as(*T, @ptrCast(@alignCast(local.value_ptr.*))).* = d;
            }
        }
        return VarResult(T){
            .found_existing = local.found_existing,
            .value_ptr = @ptrCast(@alignCast(local.value_ptr.*)),
        };
    }
}

pub fn controlVar(self: *@This(), id: u64, T: type, program_wide: bool, default: ?T) !VarResult(T) {
    return varImpl(self, id, T, default, &self.config.stage.controls, if (program_wide) &self.config.program.controls else null);
}

/// Returns the `OutputStorage` for the given ID if it exists in the stage or program output channels.
pub fn outChannel(self: *@This(), id: u64) ?*OutputStorage {
    return self.config.stage.out.get(id) orelse self.config.program.out.get(id);
}

pub fn scratchVar(self: *@This(), id: u64, T: type, default: ?T) !VarResult(T) {
    return varImpl(self, id, T, default, &self.scratch, null);
}

pub fn responseVar(self: *@This(), id: u64, T: type, program_wide: bool, default: ?T) !VarResult(T) {
    return varImpl(self, id, T, default, &self.config.stage.responses, if (program_wide) &self.config.program.responses else null);
}

//
// Stepping and breakpoint code scaffolding functions
//

/// Shorthand for `std.fmt.allocPrint` with `Processor`'s arena allocator (so it doesn't want to be freed individually)
pub fn print(self: *@This(), comptime fmt: String, args: anytype) !String {
    return self.arena.allocator().print(fmt, args);
}

/// Shorthand for `std.fmt.allocPrintZ` with `Processor`'s arena allocator (so it doesn't want to be freed individually)
pub fn printZ(self: *@This(), comptime fmt: String, args: anytype) !ZString {
    return self.arena.allocator().printSentinel(fmt, args, 0);
}

/// Stores the information about
/// - important language entities in the upper layers of currently traversed syntax tree
/// - the whole scope tree
pub const TraverseContext = struct {
    /// Parent function
    function: ?Function,
    /// Will be either the root `Processor`'s `Inserts` array or the `wrapped_expr` `Inserts array
    inserts: *Inserts,
    /// A flag to set when an instrument wants to make changes to the source code that corresponds to this contexts
    instrumented: bool = false,
    /// The nearest parent block node
    block: NodeId,
    /// The nearest parent statement node
    statement: ?analyzer.parse.Span,
    scope: *sema.Scope,

    pub const Function = struct {
        name: String,
        return_type: String,
        syntax: analyzer.syntax.FunctionDeclaration,
    };

    /// The returned `Context` has a new `scope` field which sould be deinitialized using the `Context.nestedDeinit()` method.
    pub fn nested(self: @This(), allocator: std.mem.Allocator) !@This() {
        var nested_context = self;
        nested_context.scope = try allocator.create(sema.Scope);
        nested_context.scope.* = sema.Scope{
            .functions = self.scope.functions,
            .parent = self.scope,
        };
        return nested_context;
    }

    fn collect(self: *@This(), nested_ctx: *const @This()) void {
        self.instrumented = nested_ctx.instrumented;
    }

    /// The returned `Context` has a standalone `inserts` field, which must be deinited using the `Context.inExpressionDeinit()` method.
    pub fn inExpression(self: @This(), allocator: std.mem.Allocator) !@This() {
        var inserts = try allocator.create(Inserts);
        inserts.* = .{}; // initialize default values
        inserts.init(allocator); // initialize node pool

        return TraverseContext{
            .scope = self.scope,
            .inserts = inserts,
            .instrumented = false, // The expression is instrumented separately (owns own `Inserts`), so this flag is initally false
            .block = self.block,
            .function = self.function,
            .statement = self.statement,
        };
    }

    pub fn inFunction(self: @This(), function: Function, tree: analyzer.parse.Tree, allocator: std.mem.Allocator) !@This() {
        var new = try self.nested(allocator);

        new.block = function.syntax.get(.block, tree).?.node;
        new.function = function;
        new.statement = null;
        return new;
    }

    pub fn functionDeinit(self: *@This(), allocator: std.mem.Allocator, parent: *@This()) void {
        self.nestedDeinit(allocator, parent);
    }

    /// Deinitialize the `scope` field
    pub fn nestedDeinit(self: *@This(), allocator: std.mem.Allocator, parent: *@This()) void {
        parent.collect(self);
        self.scope.deinit(allocator);
        allocator.destroy(self.scope);
    }

    /// Deinitialize the `inserts` field
    pub fn inExpressionDeinit(self: *@This(), allocator: std.mem.Allocator, parent: *@This()) void {
        parent.collect(self);
        self.inserts.deinit(allocator);
        allocator.destroy(self.inserts);
    }
};

fn extract(
    self: *const Processor,
    extractor: anytype,
    comptime field: @TypeOf(extractor).FieldEnum,
) ?@FieldType(@TypeOf(extractor).Type, @tagName(field)) {
    return extractor.get(field, self.parsed.tree);
}

fn extractNode(self: *const Processor, extractor: anytype, comptime field: @TypeOf(extractor).FieldEnum) ?NodeId {
    return if (self.extract(extractor, field)) |e| if (@hasField(@TypeOf(e), "node")) e.node else e.getNode() else null;
}

fn extractNodeForce(self: *Processor, extractor: anytype, comptime field: @TypeOf(extractor).FieldEnum) !NodeId {
    const extracted = self.extract(extractor, field) orelse {
        _ = try self.addDiagnostic(self.print("Expected {s}", .{@tagName(field)}), @src(), self.parsed.tree.nodeSpan(extractor.node), null);
        return Error.InvalidTree;
    };
    return if (@hasField(@TypeOf(extracted), "node")) extracted.node else extracted.getNode();
}

fn extractNodeSpanForce(self: *Processor, extractor: anytype, comptime field: @TypeOf(extractor).FieldEnum) !NodeId {
    const extracted = self.extract(extractor, field) orelse {
        _ = try self.addDiagnostic(self.print("Expected {s}", .{@tagName(field)}), @src(), self.parsed.tree.nodeSpan(extractor.node), null);
        return Error.InvalidTree;
    };
    return self.parsed.tree.nodeSpan(extracted.node);
}

fn extractNodeTextForce(self: *Processor, extractor: anytype, comptime field: @TypeOf(extractor).FieldEnum) !String {
    const extracted = self.extract(extractor, field) orelse {
        _ = try self.addDiagnostic(self.print("Expected {s}", .{@tagName(field)}), @src(), self.parsed.tree.nodeSpan(extractor.node), null);
        return Error.InvalidTree;
    };
    return self.parsed.tree.nodeSpan(if (@hasField(@TypeOf(extracted), "node")) extracted.node else extracted.getNode()).text(self.config.source);
}

pub fn extractParameters(
    self: *Processor,
    parameters: analyzer.syntax.ParameterList,
) ![]sema.Symbol.Type {
    const tree = self.parsed.tree;
    const source = self.config.source;
    // Allocated in arena because it must be live as long as the functions hashmap
    const allocator = self.arena.allocator();

    const parameters_count = parameters.items.length();
    var params = std.ArrayList(sema.Symbol.Type).empty;
    errdefer params.deinit(allocator);
    try params.ensureTotalCapacity(allocator, parameters_count);

    var it: analyzer.syntax.ListIterator(analyzer.syntax.Parameter) = parameters.iterator();
    var i: usize = 0;
    while (it.next(tree)) |param| : (i += 1) {
        const specifier = param.get(.specifier, tree).?;
        const s_slice = tree.nodeSpan(specifier.getNode()).text(source);
        if (!std.mem.eql(u8, s_slice, "void")) {
            params.appendAssumeCapacity(try sema.Symbol.Type.parse(allocator, s_slice));
        }
    }
    return params.toOwnedSlice(allocator);
}

pub fn extractFunction(tree: analyzer.parse.Tree, node: Processor.NodeId, source: String) Error!TraverseContext.Function {
    const func = analyzer.syntax.FunctionDeclaration.tryExtract(tree, node) orelse return Error.InvalidTree;
    const name_token = func.get(.identifier, tree) orelse return Error.InvalidTree;
    const return_type_specifier = func.get(.specifier, tree) orelse return Error.InvalidTree;
    const return_type_span = tree.nodeSpan(return_type_specifier.getNode());
    return .{
        .name = name_token.text(source, tree),
        .return_type = source[return_type_span.start..return_type_span.end],
        .syntax = func,
    };
}

/// Process and resolve inner expressions of the given node and apply the instrumentation `Inserts` immediately inside a set-off expression or
/// a temp function. // TODO temp functions
fn processExpression(
    self: *@This(),
    node: NodeId,
    context: *TraverseContext,
    options: struct { do_instruments: bool, only_children: bool, make_function: bool },
    to_replace: ?[]analyzer.parse.Span,
) common.types.FnErrorSet(@TypeOf(processNode))!?CompoundResult {
    const do_instruments = options.do_instruments;
    const only_children = options.only_children;
    const make_function = options.make_function;
    _ = make_function; //TODO
    const tree = self.parsed.tree;
    const previous = context.statement;
    if (context.statement == null) // Expression nodes must be in a statement context
    {
        // find parent statement or declaration
        const parent = Processor.findIndirectParent(tree, node, std.EnumSet(analyzer.parse.Tag).initMany(&.{ .statement, .declaration })) orelse
            blk: {
                log.warn("{s} node {d} is not in a statement context", .{ @tagName(tree.tag(node)), node });
                break :blk tree.parent(node) orelse return null;
            };

        context.statement = tree.nodeSpan(parent);

        // TODO handle loop headers and condition lists
    }
    defer context.statement = previous;

    var wrapped_ctx = try context.inExpression(self.config.allocator);
    defer wrapped_ctx.inExpressionDeinit(self.config.allocator, context);

    const wrapped_span = tree.nodeSpan(node);
    const wrapped_orig_str = wrapped_span.text(self.config.source);
    const wrapped_result = if (only_children)
        try self.processAllChildren(node, context, do_instruments)
    else
        try self.processNode(node, context, do_instruments);
    var applied = try wrapped_ctx.inserts.applyToOffseted(
        self.config.source[wrapped_span.start..wrapped_span.end],
        wrapped_span.start,
        self.config.allocator,
    );
    const wrapped_str = if (applied) |*s|
        try s.toOwnedSlice(self.config.allocator)
    else
        wrapped_orig_str;

    defer if (wrapped_str.ptr != wrapped_orig_str.ptr) self.config.allocator.free(wrapped_str);

    var result_var: ?u64 = null;

    if (context.instrumented and applied != null) // TODO resolve operator precedence
        if (context.statement) |ss| {
            const temp_rand = self.rand.next();
            // insert the wrapped code before the original statement. Assign its result into a temporary var
            try self.insertTail(
                if (wrapped_result) |w_t|
                    try self.print(
                        "{} {s}{x:8}={s};\n",
                        .{ w_t.type, templates.temp, temp_rand, wrapped_str },
                    )
                else
                    try self.print("{s};\n", .{wrapped_str}),
                ss.start,
                0,
            );

            for (to_replace orelse &.{tree.nodeSpan(tree.parent(node).?)}) |branch| {
                // replace the expression with the temp result variable
                try self.insertTail(
                    try self.print("{s}{x:8}", .{ templates.temp, temp_rand }),
                    branch.start,
                    branch.length(),
                );
            }

            result_var = temp_rand;
        } else try self.addDiagnostic(Error.InvalidTree, @src(), wrapped_span, @errorReturnTrace());

    return wrapped_result;
}

/// Returns the result of the last child processed
fn processAllChildren(
    self: *@This(),
    node: NodeId,
    context: *TraverseContext,
    do_instruments: bool,
) common.types.FnErrorSet(@TypeOf(processNode))!?CompoundResult {
    std.debug.assert(self.parsed.tree.tag(node).isSyntax());
    const children = self.parsed.tree.children(node);
    var result: ?CompoundResult = null;
    for (children.start..children.end) |child| {
        result = try self.processNode(@intCast(child), context, do_instruments);
    }
    return result;
}

fn processInstrumentsImpl(
    self: *@This(),
    node: NodeId,
    result: ?CompoundResult,
    context: *TraverseContext,
    processed: *std.AutoHashMapUnmanaged(Instrument.ID, void),
    instruments: []const Instrument,
) !void {
    for (instruments) |instrument| {
        if (!processed.contains(instrument.id)) {
            _ = try processed.getOrPut(self.config.allocator, instrument.id);
            if (instrument.dependencies) |deps| {
                var deps_array = std.ArrayList(Processor.Instrument).empty;
                defer deps_array.deinit(self.config.allocator);

                for (deps) |dep| {
                    for (self.config.instruments_any) |dep_instr| {
                        if (dep_instr.id == dep) {
                            try deps_array.append(self.config.allocator, dep_instr);
                            break;
                        }
                    } else {
                        var it = self.config.instruments_scoped.iterator();
                        find_id: while (it.next()) |scoped_instrs| {
                            for (scoped_instrs.value.items) |dep_instr| {
                                if (dep_instr.id == dep) {
                                    try deps_array.append(self.config.allocator, dep_instr);
                                    break :find_id;
                                }
                            }
                        }
                    }
                }
                try self.processInstrumentsImpl(node, result, context, processed, deps_array.items);
            }
            if (instrument.instrument) |i| {
                const payload = if (result) |r| try r.toPayload(self.config.allocator) else null;
                defer if (payload) |p| {
                    self.config.allocator.free(std.mem.span(p.type.basic));
                    if (p.type.array) |a| self.config.allocator.free(std.mem.span(a));
                };

                i(self, node, if (payload) |*p| p else null, context) catch |err| {
                    try self.addDiagnostic(err, @src(), self.parsed.tree.nodeSpan(node), @errorReturnTrace());
                };
            }
        }
    }
}

/// This function should be called on every tree's node after the node's type has been resolved.
fn processInstruments(self: *@This(), node: NodeId, result: ?CompoundResult, context: *TraverseContext) !void {
    var processed = std.AutoHashMapUnmanaged(Instrument.ID, void).empty;
    defer processed.deinit(self.config.allocator);

    try self.processInstrumentsImpl(node, result, context, &processed, self.config.instruments_any);
    const tag = self.parsed.tree.tag(node);

    if (self.config.instruments_scoped.getPtr(tag)) |scoped| {
        for (scoped.items) |instrument| {
            if (!processed.contains(instrument.id)) {
                log.debug("Instrumenting {s} at {d} by {x}", .{ @tagName(tag), self.parsed.tree.nodeSpanExtreme(node, .start), instrument.id });
            }
        }
        try self.processInstrumentsImpl(node, result, context, &processed, scoped.items);
    }
}

const BlockOrStatement = union(enum) {
    pub const extractor = analyzer.syntax.UnionExtractorMixin(@This());
    pub const extract = extractor.extract;
    pub const getNode = extractor.getNode;
    pub const match = extractor.match;
    pub const tryExtract = extractor.extractor.tryExtract;
    block: analyzer.syntax.Block,

    statement: analyzer.syntax.Statement,
};

// zlinter-disable declaration_naming - Extractors are TitleCase
const DoLoop = analyzer.syntax.Extractor(.statement, struct {
    keyword_do: analyzer.syntax.Token(.keyword_do),
    block: BlockOrStatement,
    keyword_while: analyzer.syntax.Token(.keyword_while),
    condition_list: analyzer.syntax.ConditionList,
});

const ForLoop = analyzer.syntax.Extractor(.statement, struct {
    keyword_for: analyzer.syntax.Token(.keyword_for),
    condition_list: analyzer.syntax.ConditionList,
    block: BlockOrStatement,
});

const WhileLoop = analyzer.syntax.Extractor(.statement, struct {
    keyword_while: analyzer.syntax.Token(.keyword_while),
    condition_list: analyzer.syntax.ConditionList,
    block: BlockOrStatement,
});

// zlinter-enable declaration_naming

/// Process a tree node recursively. Depth-first traversal.
/// Performs type resolution and optionally runs instrumentation.
/// Fills the context with variables and scopes.
///
/// Not running instrumentation can be useful if the node's type lies outside of the node itself (e.g. function return type).
/// The instruments can be then run separately by calling `processInstruments`.
fn processNode(
    self: *@This(),
    node: NodeId,
    context: *TraverseContext,
    do_instruments: bool,
) common.types.FnErrorSet(@TypeOf(resolveNode))!?CompoundResult {
    const result = try self.resolveNode(node, context, do_instruments);
    if (do_instruments) {
        try self.processInstruments(node, result, context);
    }
    return result;
}

/// Fills the `context`'s scope with this variable and if it is constant, also assignes the value to `symbol`
fn processVariable(
    self: *@This(),
    variable: analyzer.syntax.VariableDeclaration,
    symbol: *sema.Symbol.Content,
    context: *TraverseContext,
    do_instruments: bool,
) common.types.FnErrorSet(@TypeOf(resolveNode))!void {
    const var_node = variable.node;
    const var_node_text = self.parsed.tree.nodeSpan(var_node).text(self.config.source);
    if (try self.resolveNode(var_node, context, false)) |var_result| {
        if (var_result.constant) |cons| {
            symbol.constant = cons;
        }
    }

    try context.scope.fillVariable(self.config.allocator, var_node_text, symbol.*);
    if (do_instruments) {
        try self.processInstruments(var_node, symbol.*, context);
    }
}

/// Resolves the type of the given node and optionally runs instrumentation *only on *children** nodes.
/// Fills the context with variables and scopes.
fn resolveNode(self: *@This(), node: NodeId, context: *TraverseContext, do_instruments: bool) !?CompoundResult {
    const tree = self.parsed.tree;
    const source = self.config.source;
    return switch (tree.tag(node)) { // TODO serialize the recursive traversal
        .array, .parenthized => { // array indexing and parenthized expression has three children: open, value, close
            const children = tree.children(node);
            if (children.length() == 3) {
                _ = try self.processNode(children.start, context, do_instruments);
                // return the thing inside
                const result = try self.processNode(children.start + 1, context, do_instruments);
                _ = try self.processNode(children.start + 2, context, do_instruments);

                return result;
            } else return null;
        },
        .selection => {
            const selection = analyzer.syntax.Selection.tryExtract(tree, node) orelse return Error.InvalidTree;
            const target = try self.extractNodeForce(selection, .target);
            const field = try self.extractNodeTextForce(selection, .field);
            const result = if (try self.processNode(target, context, do_instruments)) |target_t|
                try context.scope.resolveSelection(target_t, field)
            else
                null;

            _ = try self.processNode(try self.extractNodeForce(selection, .@"."), context, do_instruments);
            return result;
        },
        .statement => {
            const previous = context.statement;
            // set the context.statement field
            var loop_block: ?struct {
                block: NodeId,
                nested: ?TraverseContext = null,
            } = blk: {
                if (ForLoop.tryExtract(tree, node)) |for_loop| if (self.extractNode(for_loop, .keyword_for)) |for_kw| {
                    _ = try self.processNode(for_kw, context, do_instruments);

                    var nested = try context.nested(self.config.allocator);

                    const cond: analyzer.syntax.ConditionList = self.extract(for_loop, .condition_list) orelse return Error.InvalidTree;
                    _ = try self.processExpression(
                        cond.node,
                        &nested,
                        .{ .do_instruments = do_instruments, .only_children = true, .make_function = true },
                        null,
                    );
                    // TODO how to place guards into more branches simultaneously?

                    //TODO support breaking execution inside the loop header
                    break :blk if (self.extractNode(for_loop, .block)) |block| .{ .block = block, .nested = nested } else {
                        nested.nestedDeinit(self.config.allocator, context);
                        break :blk null;
                    };
                };

                if (WhileLoop.tryExtract(tree, node)) |while_loop| if (self.extractNode(while_loop, .keyword_while)) |while_kw| {
                    _ = try self.processNode(while_kw, context, do_instruments);
                    _ = try self.processExpression(
                        try self.extractNodeForce(while_loop, .condition_list),
                        context,
                        .{ .do_instruments = do_instruments, .only_children = true, .make_function = true },
                        null,
                    );

                    break :blk if (self.extractNode(while_loop, .block)) |block| .{ .block = block } else null;
                };

                if (DoLoop.tryExtract(tree, node)) |do_loop| if (self.extractNode(do_loop, .keyword_do)) |do_kw| {
                    _ = try self.processNode(do_kw, context, do_instruments);
                    _ = try self.processNode(try self.extractNodeForce(do_loop, .keyword_while), context, do_instruments);
                    _ = try self.processExpression(
                        try self.extractNodeForce(do_loop, .condition_list),
                        context,
                        .{ .do_instruments = do_instruments, .only_children = true, .make_function = true },
                        null,
                    );

                    break :blk if (self.extractNode(do_loop, .block)) |block| .{ .block = block } else null;
                };

                break :blk null;
            };

            const result = if (loop_block) |*b| blk: {
                const s = tree.nodeSpan(b.block);
                // wrap in parenthesis
                try self.insertHead("{", s.start);
                try self.insertTail("}", s.end, 0);
                context.statement = s;
                defer if (b.nested) |*n| n.nestedDeinit(self.config.allocator, context);

                break :blk try self.processNode(b.block, if (b.nested) |*n| n else context, do_instruments);
            } else blk: {
                context.statement = tree.nodeSpan(node);
                break :blk try self.processAllChildren(node, context, do_instruments);
            };

            context.statement = previous; // Pop out from the statement context
            return result;
        },
        .struct_specifier => {
            const struct_spec = analyzer.syntax.StructSpecifier.tryExtract(tree, node) orelse return Error.InvalidTree;
            _ = try self.processNode(try self.extractNodeForce(struct_spec, .keyword_struct), context, do_instruments);
            const name = try self.extractNodeTextForce(struct_spec, .name);

            const new_type = try context.scope.getOrPutType(self.config.allocator, name);
            if (self.extract(struct_spec, .fields)) |f| {
                var it = f.get(tree).iterator();
                while (it.next(tree)) |field| {
                    const field_spec = try self.processNode(
                        try self.extractNodeForce(field, .specifier),
                        context,
                        do_instruments,
                    ) orelse //return Error.Resolution;
                        sema.Symbol.Content{ .type = .{ .basic = sema.types.float } };

                    const field_vars = self.extract(field, .variables) orelse return Error.InvalidTree;
                    var it2 = field_vars.iterator();
                    while (it2.next(tree)) |variable| {
                        const var_name = try self.extractNodeTextForce(variable, .name);
                        try new_type.put(self.config.allocator, var_name, field_spec.type);
                    }
                }
            }

            return CompoundResult{ .type = .{
                .basic = name,
            } };
        },
        // expression itself is not a tree node, so we must enumerate all the nodes that shoud be processed as "expressions"
        .argument, .expression_sequence, .condition_list, .initializer => //
        try self.processExpression(
            node,
            context,
            .{ .do_instruments = do_instruments, .only_children = true, .make_function = false },
            null,
        ),

        .prefix => { // TODO propagate constants even if statically imperatively assigned in different statements
            const prefix = analyzer.syntax.PrefixExpression.tryExtract(tree, node) orelse return Error.InvalidTree;
            var t = try self.processNode(try self.extractNodeForce(prefix, .expression), context, do_instruments);
            const op = self.extract(prefix, .op) orelse return Error.InvalidTree;
            _ = try self.processNode(op.getNode(), context, do_instruments);

            if (t) |*ex| if (ex.constant) |cons| {
                ex.constant =
                    switch (op.inner) {
                        .@"+" => cons,
                        .@"-" => 0, // TODO now tracking only unsigned constants
                        .@"!" => if (cons == 0) 1 else 0,
                        .@"~" => ~cons,
                        .@"++" => cons + 1,
                        .@"--" => cons - 1,
                    };
            };

            return t;
        },
        .call => {
            const call = analyzer.syntax.Call.tryExtract(tree, node) orelse return Error.InvalidTree;

            const arguments = call.get(.arguments, tree);

            var first_arg: ?sema.Symbol.Content = null;
            var argument_types = std.ArrayList(sema.Symbol.Type).empty;
            defer argument_types.deinit(self.config.allocator);

            if (arguments) |args| {
                var it = args.iterator();
                var i: usize = 0;
                try argument_types.ensureTotalCapacity(self.config.allocator, args.items.length());
                while (it.next(tree)) |arg| : (i += 1) {
                    const arg_result = try self.processNode(arg.node, context, do_instruments) orelse //return Error.Resolution;
                        sema.Symbol.Content{ .type = .{ .basic = sema.types.float } }; // fall back to float
                    if (i == 0) {
                        first_arg = arg_result;
                    }
                    argument_types.appendAssumeCapacity(arg_result.type);
                }

                _ = try self.processInstruments(args.node, null, context);
            }

            if (call.get(.identifier, tree)) |identifier| {
                const name = identifier.text(source, tree);

                return try context.scope.resolveFunction(
                    self.config.allocator,
                    .{ .name = name, .parameters = argument_types.items },
                    &self.config.spec,
                    first_arg,
                );
            } else
            // the call does not have a simple identifier, so it is probably an array.length() call
            // so fall back to uint
            {
                return sema.Symbol.Content{ .type = .{ .basic = sema.types.uint } };
            }
        },
        .if_branch, .else_branch => {
            // if(a(ahoj) == 1) {
            //
            // } else if(a(ahoj) == 2) {
            //  // we must wrap the elseif
            // }

            const children = tree.children(node);
            for (children.start..children.end) |child| {
                switch (tree.tag(child)) {
                    .statement, .declaration => {
                        const block_span = tree.nodeSpan(@intCast(child));
                        if (block_span.start >= block_span.end) continue;
                        try self.insertHead("{", block_span.start);
                        try self.insertTail("}", block_span.end, 0);
                    },
                    else => {},
                }
            }

            _ = try self.processAllChildren(node, context, do_instruments);
            return null;
        },
        .block => { // every code block (including function body) is a scope different than its parent (parameters are also different scope)
            var nested = try context.nested(self.config.allocator);
            defer nested.nestedDeinit(self.config.allocator, context);
            _ = try self.processAllChildren(node, &nested, do_instruments);

            return null;
        },
        .function_declaration => { // when entering a function scope
            const fn_extract = try extractFunction(tree, node, source);
            var fn_context = try context.inFunction(fn_extract, tree, self.config.allocator);
            defer fn_context.functionDeinit(self.config.allocator, context);

            _ = try self.processAllChildren(node, &fn_context, do_instruments);
            return null;
        },
        .parameter => { // Parameter is processed similar to .declaration
            if (analyzer.syntax.Parameter.tryExtract(tree, node)) |parameter| {
                // Qualifier
                if (self.extractNode(parameter, .qualifiers)) |q| _ = try self.processNode(q, context, do_instruments);
                // Type specifier
                var t = try self.processNode(try self.extractNodeForce(parameter, .specifier), context, do_instruments) orelse
                    //return Error.Resolution;
                    sema.Symbol.Content{ .type = .{ .basic = sema.types.float } };

                // Variable name
                if (parameter.get(.variable, tree)) |variable| {
                    try self.processVariable(variable, &t, context, do_instruments);
                }

                // Comma
                if (self.extractNode(parameter, .comma)) |c| {
                    _ = try self.processNode(c, context, do_instruments);
                }

                return t;
            } else return Error.InvalidTree;
        },
        .array_specifier => if (analyzer.syntax.ArraySpecifier(analyzer.syntax.Selectable).tryExtract(tree, node)) |array| {
            var result = try self.processNode(array.prefix(tree).?.node, context, do_instruments);
            // process the rest of the array specifier
            var it = array.iterator();
            var i: usize = 0;
            while (it.next(tree)) |a| : (i += 1) {
                const indexer = try self.processNode(a.node, context, do_instruments);
                if (result) |*r| {
                    if (r.type == .array) {
                        r.type.array.dim[i] = if (indexer) |ii| ii.constant orelse 0 else 0;
                    } else {
                        r.type = .{ .array = .{
                            .dim = try self.arena.allocator().alloc(usize, array.items.length()),
                            .base = r.type.basic,
                        } };

                        r.type.array.dim[0] = if (indexer) |ii| ii.constant orelse 0 else 0;
                    }
                }
            }

            return result;
        } else return Error.InvalidTree,

        .conditional => {
            const cond = analyzer.syntax.ConditionalExpression.tryExtract(tree, node) orelse return Error.InvalidTree;
            const cond_result = try self.processNode(try self.extractNodeForce(cond, .condition), context, do_instruments);

            _ = try self.processNode(try self.extractNodeForce(cond, .@"?"), context, do_instruments);

            const true_result = try self.processNode(try self.extractNodeForce(cond, .true_expr), context, do_instruments);
            _ = try self.processNode(try self.extractNodeForce(cond, .@":"), context, do_instruments);
            const false_result = try self.processNode(try self.extractNodeForce(cond, .false_expr), context, do_instruments);

            return if (cond_result) |c| if (c.constant) |con|
                if (con != 0) true_result else false_result
            else
                null else null;
        },
        .identifier => // NOT processed when inside selection (see .selection prong)
        // resolve as a variable
        try context.scope.resolveVariable(self.config.allocator, tree.token(node).text(source), &self.config.spec) orelse
            // resolve as an user type name
            try context.scope.resolveType(self.config.allocator, tree.token(node).text(source), &self.config.spec) orelse
            // Fall back to resolving this identifier as a type itself (for example when processing a function declaration return type identifier)
            CompoundResult{ .type = .{ .basic = tree.token(node).text(source) } },
        .infix => {
            const infix = analyzer.syntax.InfixExpression.tryExtract(tree, node) orelse return Error.InvalidTree;
            const result = if (infix.get(.op, tree)) |op| if (infix.get(.left, tree)) |left|
                if (try self.processExpression(
                    left.node,
                    context,
                    .{ .do_instruments = do_instruments, .only_children = false, .make_function = false },
                    null,
                )) |left_result|
                    sema.resolveInfix(op.inner, left_result, if (infix.get(.right, tree)) |right|
                        try self.processExpression(
                            right.node,
                            context,
                            .{ .do_instruments = do_instruments, .only_children = false, .make_function = false },
                            null,
                        )
                    else
                        null)
                else
                    null
            else
                null else null;

            return result;
        },
        .postfix => {
            const postfix = analyzer.syntax.PostfixExpression.tryExtract(tree, node) orelse return Error.InvalidTree;
            const result = if (postfix.get(.expression, tree)) |ex|
                try self.processExpression(
                    ex.node,
                    context,
                    .{ .do_instruments = do_instruments, .only_children = false, .make_function = false },
                    null,
                )
            else
                null;
            // ignore the operator and return the previous value
            _ = try self.processNode(try self.extractNodeForce(postfix, .op), context, do_instruments);

            return result;
        },
        .number => sema.resolveNumber(tree.token(node).text(source)),
        .declaration => {
            const declaration = analyzer.syntax.Declaration.tryExtract(tree, node) orelse return Error.InvalidTree;

            const previous = context.statement;
            context.statement = tree.nodeSpan(node);
            defer context.statement = previous;

            // Qualifier
            if (self.extractNode(declaration, .qualifiers)) |qualifiers| {
                _ = try self.processNode(qualifiers, context, do_instruments);
            }
            // Type specifier
            var t = try self.processNode(
                try self.extractNodeForce(declaration, .specifier),
                context,
                do_instruments,
            ) orelse //return Error.Resolution;
                sema.Symbol.Content{
                    .type = .{ .basic = sema.types.float },
                };

            // Variables
            if (self.extract(declaration, .variables)) |variables| {
                var it: analyzer.syntax.Variables.Iterator = variables.iterator();
                while (it.next(tree)) |variable| try self.processVariable(variable, &t, context, do_instruments);
                if (do_instruments) {
                    try self.processInstruments(variables.getNode(), t, context);
                }
            }

            // Semicolon
            if (self.extractNode(declaration, .semi)) |semi| {
                _ = try self.processNode(semi, context, do_instruments);
            }
            return t;
        },
        else => |tag| if (tag.isSyntax()) try self.processAllChildren(node, context, do_instruments) else null,
        // .arguments_list => processed inside .call
        // .variable_declaration, .variable_declaration_list => returns constant or just process all children
    };
}

/// Do not pass compile-time strings to this function, as they are not copied
pub fn insertHeadFree(self: *@This(), string: String, offset: usize) std.mem.Allocator.Error!void {
    return self.inserts.insertHeadFree(string, offset);
}

/// Do not pass compile-time strings to this function, as they are not copied
pub fn insertTailFree(self: *@This(), string: String, offset: usize, consume_next: u32) std.mem.Allocator.Error!void {
    return self.inserts.insertTailFree(string, offset, consume_next);
}

/// This function bypasses the context's `inserts` so it should be used carefully when inserting code into expressions
pub fn insertHead(self: *@This(), string: String, offset: usize) std.mem.Allocator.Error!void {
    return self.inserts.insertHead(string, offset);
}

/// Insert a string after the last detected directive in source code.
/// The directive should end with newline because preprocessor defintions must not have anything before them on the line.
pub fn insertDirective(self: *@This(), string: String) std.mem.Allocator.Error!void {
    return self.insertHead(string, self.after_directives);
}

/// Inserts a string after all the decls and uniforms
pub fn insertFunction(self: *@This(), string: String) std.mem.Allocator.Error!void {
    return self.insertTail(string, @max(self.after_directives, self.last_interface_decl, self.last_uniform_decl), 0);
}

/// This function bypasses the context's `inserts` so it should be used carefully when inserting code into expressions
pub fn insertTail(self: *@This(), string: String, offset: usize, consume_next: u32) std.mem.Allocator.Error!void {
    return self.inserts.insertTail(string, offset, consume_next);
}

/// Insert a string after the last detected output interface declaration in the source code
pub fn insertInterface(self: *@This(), string: String) std.mem.Allocator.Error!void {
    return self.insertHead(string, self.last_interface_decl);
}

/// Insert a string after the last detected uniform declaration in the source code
pub fn insertUniform(self: *@This(), string: String) std.mem.Allocator.Error!void {
    return self.insertHead(string, self.last_uniform_decl);
}

pub fn pickSource(self: *@This(), context: *const TraverseContext, from: usize, to: usize) String {
    const entry = context.inserts.inserts.getEntryFor(.{ .offset = from });
    if (entry.node) |node| {
        if (node.key.consume_next == to - from) {
            if (node.key.inserts.last) |last| {
                node.key.picked = true;
                return last.data.string;
            }
        }
    }

    return self.config.source[from..to];
}

/// Gets processor's result and frees the working memory.
/// Returns the new source code with the inserted instrumentation or null if no changes were made by the instrumentation
pub fn apply(self: *@This()) !?ZString {
    var parts = try self.inserts.applyTo(self.config.source, self.config.allocator) orelse {
        try self.addDiagnostic(
            try self.print("Instrumentation was requested but no inserts were generated for stage {s}", .{@tagName(self.config.stage_type)}),
            null,
            null,
            null,
        );
        return null;
    };

    return try parts.toOwnedSliceSentinel(self.config.allocator, 0);
}

/// NOTE: When an error union is passed as `value`, the diagnostic is added only if the error has occured (so if you want to include it forcibly,
/// try or catch it before calling this function)
fn addDiagnostic(
    self: *@This(),
    value: anytype,
    source: ?std.lang.SourceLocation,
    span: ?analyzer.parse.Span,
    trace: ?*std.lang.StackTrace,
) std.mem.Allocator.Error!switch (@typeInfo(@TypeOf(value))) {
    .error_union => |err_un| ?err_un.payload,
    else => void,
} {
    const info = @typeInfo(@TypeOf(value));
    const err_name_or_val = switch (info) {
        .error_union => if (value) |success| {
            return success;
        } else |err| @errorName(err),
        .error_set => @errorName(value),
        else => value,
    };

    if (echo_diagnostics) {
        if (trace) |t| {
            log.debug("Diagnostic {s} at {}", .{ err_name_or_val, t });
        } else if (source) |s| {
            log.debug("Diagnostic {s} at {s}:{d}:{d} ({s})", .{ err_name_or_val, s.file, s.line, s.column, s.fn_name });
        } else {
            log.debug("Diagnostic {s}", .{err_name_or_val});
        }
    }
    try self.config.stage.diagnostics.append(self.config.allocator, .{
        .d = analyzer.parse.Diagnostic{
            .message = err_name_or_val,
            .span = span orelse .{ .start = 0, .end = 0 },
        },
        .free = switch (info) {
            .pointer => |p| p.size == .slice,
            else => false,
        },
    });

    switch (info) {
        .error_union => |err_un| if (err_un.payload != void) return value catch null,
        else => {},
    }
}

/// A data structure for storing a collection of "insert" operations to be applied to a source code.
/// Internally represented by a "treap" of doubly linked lists of `TaggedString` nodes.
pub const Inserts = struct {
    pub const TaggedString = struct {
        node: std.DoublyLinkedList.Node = .{},
        free: bool,
        string: String,
    };
    pub const Insert = struct {
        consume_next: u32 = 0,
        /// offset in the original non-instrumented source code
        offset: usize,
        /// Has the insert been picked up by a different insert?
        picked: bool = false,
        inserts: std.DoublyLinkedList,

        pub fn order(a: @This(), b: @This()) std.math.Order {
            return std.math.order(a.offset, b.offset);
        }
    };
    pub const Treap = std.Treap(Insert, Insert.order);
    inserts: Treap = .{},
    /// zlinter-disable-next-line no_unsafe_undefined - assigned in init()
    allocator: std.mem.Allocator = undefined,

    /// zlinter-disable-next-line no_unsafe_undefined - assigned in init()
    node_pool: std.heap.MemoryPool(Treap.Node) = undefined,
    /// zlinter-disable-next-line no_unsafe_undefined - assigned in init()
    lnode_pool: std.heap.MemoryPool(std.DoublyLinkedList.Node) = undefined,

    pub fn init(self: *@This(), allocator: std.mem.Allocator) void {
        self.allocator = allocator;
        self.node_pool = .empty;
        self.lnode_pool = .empty;
    }

    pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
        // deinit contents
        var it = self.inserts.inorderIterator();
        while (it.current) |node| : (_ = it.next()) {
            while (node.key.inserts.pop()) |item_node| {
                const item: *TaggedString = @fieldParentPtr("node", item_node);
                if (item.free) {
                    allocator.free(item.string);
                }
            }
        }

        // deinit the wrapping nodes
        self.node_pool.deinit(allocator);
        self.lnode_pool.deinit(allocator);
    }

    /// Used for variable watches (needto be executed before a breakpoint)
    pub fn insertHead(self: *@This(), string: String, offset: usize) std.mem.Allocator.Error!void {
        try self.insertHeadImpl(string, offset, false);
    }

    /// Used for variable watches (needto be executed before a breakpoint).
    /// The `string` will be freed after the `Inserts` is deinitialized.
    pub fn insertHeadFree(self: *@This(), string: String, offset: usize) std.mem.Allocator.Error!void {
        try self.insertHeadImpl(string, offset, true);
    }

    fn insertHeadImpl(self: *@This(), string: String, offset: usize, free: bool) std.mem.Allocator.Error!void {
        var entry = self.inserts.getEntryFor(.{ .offset = offset, .inserts = .{} });
        const new_lnode = try self.lnode_pool.create(self.allocator);
        const new_tagged: *TaggedString = @fieldParentPtr("node", new_lnode);
        new_tagged.* = .{ .string = string, .free = free };
        if (entry.node) |node| {
            node.key.inserts.prepend(new_lnode);
        } else {
            const new_node = try self.node_pool.create(self.allocator);
            entry.key.inserts.prepend(new_lnode);
            entry.set(new_node);
        }
    }

    /// Used for exmaple for breakpoints (after a breakpoint no action should occur)
    /// Consume next `consume_next` characters after the inserted string
    pub fn insertTail(self: *@This(), string: String, offset: usize, consume_next: u32) std.mem.Allocator.Error!void {
        try self.insertTailImpl(string, offset, consume_next, false);
    }
    /// Used for example for breakpoints (after a breakpoint no action should occur).
    /// Consume next `consume_next` characters after the inserted string.
    /// The `string` will be freed after the `Inserts` is deinitialized.
    pub fn insertTailFree(self: *@This(), string: String, offset: usize, consume_next: u32) std.mem.Allocator.Error!void {
        try self.insertTailImpl(string, offset, consume_next, true);
    }

    fn insertTailImpl(self: *@This(), string: String, offset: usize, consume_next: u32, free: bool) std.mem.Allocator.Error!void {
        var entry = self.inserts.getEntryFor(Insert{
            .offset = offset,
            .consume_next = consume_next,
            .inserts = .{},
        });
        const new_lnode = try self.lnode_pool.create(self.allocator);
        const new_tagged: *TaggedString = @fieldParentPtr("node", new_lnode);
        new_tagged.* = .{ .string = string, .free = free };
        if (entry.node) |node| {
            node.key.inserts.append(new_lnode);
            if (node.key.consume_next != consume_next) {
                log.warn("Insert '{s}' at {d} consume clash: {d} over {d}", .{ string, offset, consume_next, node.key.consume_next });
                node.key.consume_next = @max(node.key.consume_next, consume_next);
            }
        } else {
            const new_node = try self.node_pool.create(self.allocator);
            entry.key.inserts.append(new_lnode);
            entry.set(new_node);
        }
        if (builtin.optimize == .debug) if (entry.node) |node| {
            if (node.prev()) |prev| {
                if (prev.key.offset + prev.key.consume_next > offset) {
                    const last_tagged: *TaggedString = @fieldParentPtr("node", prev.key.inserts.last.?);
                    log.warn("Inserting '{s}' at {d} into overlapping '{s}' at {d} (consumes {d}, overlap by {d})", .{
                        string,
                        offset,
                        last_tagged.string,
                        prev.key.offset,
                        prev.key.consume_next,
                        prev.key.offset + prev.key.consume_next - offset,
                    });
                }
            }
        };
    }

    pub fn applyTo(self: *@This(), source: String, allocator: std.mem.Allocator) !?std.ArrayList(u8) {
        return self.applyToOffseted(source, 0, allocator);
    }

    /// Apply the inserts to the source code which has cut the first `offset` characters. Useful when processing only a part of the source code.
    pub fn applyToOffseted(self: *@This(), source: String, offset: usize, allocator: std.mem.Allocator) !?std.ArrayList(u8) {
        var result = try std.ArrayList(u8).initCapacity(allocator, source.len + 1);

        var it = self.inserts.inorderIterator(); //Why can't I iterate on const Treap?
        if (it.current == null) {
            result.deinit(allocator);
            return null;
        } else {
            var previous: ?*Treap.Node = null;
            while (it.next()) |node| : (previous = node) { //for each insert
                const inserts = node.key.inserts;

                const prev_offset =
                    if (previous) |prev| blk: {
                        if (prev.key.offset > node.key.offset) {
                            if (it.next()) |nexter| {
                                const nexter_tagged: *TaggedString = @fieldParentPtr("node", nexter.key.inserts.first.?);
                                log.debug(
                                    "Nexter at {d}, cons {d}: {s}",
                                    .{ nexter.key.offset, nexter.key.consume_next, nexter_tagged.string },
                                );
                            }
                            // write the rest of code
                            try result.appendSlice(allocator, source[prev.key.offset + prev.key.consume_next - offset ..]);
                            break;
                        }
                        const prev_combined = prev.key.offset + prev.key.consume_next;
                        if (prev_combined > node.key.offset) {
                            const prev_tagged: *TaggedString = @fieldParentPtr("node", prev.key.inserts.last.?);
                            const node_tagged: *TaggedString = @fieldParentPtr("node", node.key.inserts.first.?);
                            log.warn("Previous insert '{s}' at {d} consumes {d} and overlaps by {d} this: '{s}'", .{
                                prev_tagged.string,
                                prev.key.offset,
                                prev.key.consume_next,
                                prev_combined - node.key.offset,
                                node_tagged.string,
                            });
                        }
                        break :blk prev_combined;
                    } else 0;
                // write the code before the insert and the previous insert
                try result.appendSlice(allocator, source[@min(prev_offset, node.key.offset) - offset .. node.key.offset - offset]);

                // write the inserts
                if (!node.key.picked) { // TODO picked on individual TaggedStrings
                    var inserts_iter = inserts.first;
                    while (inserts_iter) |inserts_node| : (inserts_iter = inserts_node.next) { //for each part to insert at the same offset
                        const to_insert: *TaggedString = @fieldParentPtr("node", inserts_node);
                        // skip multiple consecutive newlines
                        var from: usize = 0;
                        if (result.items.len > 0 and result.items[result.items.len - 1] == '\n') {
                            while (from < to_insert.string.len) : (from += 1) {
                                if (to_insert.string[from] != '\n') break;
                            }
                        }
                        try result.appendSlice(allocator, to_insert.string[from..]);
                    }
                }
            } else {
                // write the rest of code
                const from = previous.?.key.offset + previous.?.key.consume_next - offset;
                if (from < source.len) {
                    try result.appendSlice(allocator, source[from..]);
                }
            }
        }
        return result;
    }
};

/// Specifies an interface for accessing storage into which shaders can write its outputs
// TODO deinit on new instrumentation (or deinit the ReadbacK? I don't know what I meant...)
pub const OutputStorage = struct {
    location: OutputStorage.Location,

    //
    // Readback hints
    //
    /// Size specification hint for the consuming client instrument
    size: usize = 0,
    /// Output channels are meant to be read back for use by the instrument clients each time the shader is executed. Set this flag to true to disable
    /// the automatic readback.
    lazy: bool = false,
    /// This can be specified for the backend instrument clients to not read the whole buffer, but only a part of it.
    readback_offset: usize = 0,
    /// Fill the storage with zeroes before each draw/compute call
    zero: bool = false,

    /// Does not copy name
    fn nextInterface(
        config: *Processor.Config,
        format: Location.Format,
        fit_into_component: ?OutputStorage.Location,
        component: ?usize,
    ) !OutputStorage {
        switch (config.stage_type) {
            .gl_fragment, .vk_fragment, .gl_vertex, .vk_vertex => {
                if (fit_into_component) |another_stor| {
                    if (another_stor == .interface and component != null) {
                        return OutputStorage{
                            .location = .{ .interface = .{
                                .location = another_stor.interface.location,
                                .component = component.?,
                                .format = format,
                            } },
                        };
                    }
                }
                // these can have output interfaces
                var candidate: usize = 0;
                for (config.used_interface.items) |loc| {
                    if (loc > candidate) {
                        if (loc >= config.used_interface.items.len) {
                            try config.used_interface.append(config.allocator, candidate);
                        } else {
                            try config.used_interface.insert(config.allocator, loc, candidate);
                        }
                        return OutputStorage{ .location = .{ .interface = .{ .location = candidate, .format = format } } };
                    }
                    candidate = loc + 1;
                }
                if (candidate < config.max_interface) {
                    try config.used_interface.append(config.allocator, candidate);
                    return OutputStorage{ .location = .{ .interface = .{ .location = candidate, .format = format } } };
                }
            },
            else => {
                // other stages cannot have direct output interfaces
            },
        }
        return Error.OutOfStorage;
    }

    /// Does not copy name
    fn nextBuffer(
        config: *Processor.Config,
    ) !OutputStorage {
        if (config.support.buffers) {
            var binding_i: usize = 0;
            for (0.., config.used_buffers.items) |i, used| {
                if (used > binding_i) {
                    try config.used_buffers.insert(config.allocator, i, binding_i);
                    return OutputStorage{ .location = .{ .buffer = .{ .binding = binding_i } } };
                }
                binding_i = used + 1;
            }
            if (binding_i < config.max_buffers) {
                try config.used_buffers.append(config.allocator, binding_i);
                return OutputStorage{ .location = .{ .buffer = .{ .binding = binding_i } } };
            }
        }
        return Error.OutOfStorage;
    }

    /// Does not copy name
    fn nextPreferBuffer(
        config: *Processor.Config,
        format: Location.Format,
        fit_into: ?OutputStorage.Location,
        component: ?usize,
    ) !OutputStorage {
        return nextBuffer(config) catch nextInterface(config, format, fit_into, component);
    }

    pub const ID = u64;

    pub const Location = union(enum) {
        /// binding number (for SSBOs)
        buffer: Buffer,
        /// output interface location (attachment, transform feedback varying). Not available for all stages, but is more compatible (GLES...)
        interface: Interface,

        pub const Buffer = struct {
            binding: usize,
            offset: usize = 0,
        };
        pub const Interface = struct {
            location: usize,
            component: usize = 0,
            format: Format,
            /// readback offset in pixels
            x: usize = 0,
            y: usize = 0,
        };

        // zlinter-disable field_naming - named after GL format specifiers
        // zlinter-disable field_ordering - ordered by size, not by type
        pub const Format = enum {
            @"4U8",
            @"4F8",
            @"4I8",
            @"4U16",
            @"4I16",
            @"4F16",
            @"4U32",
            @"4I32",
            @"4F32",
            @"3U8",
            @"3F8",
            @"3I8",
            @"3U16",
            @"3I16",
            @"3F16",
            @"3U32",
            @"3I32",
            @"3F32",
            @"2U8",
            @"2F8",
            @"2I8",
            @"2U16",
            @"2I16",
            @"2F16",
            @"2U32",
            @"2I32",
            @"2F32",
            @"1U8",
            @"1F8",
            @"1I8",
            @"1U16",
            @"1I16",
            @"1F16",
            @"1U32",
            @"1I32",
            @"1F32",
            // zlinter-enable field_naming
            // zlinter-enable field_ordering

            /// Converts this GLSL format base type to Zig data type
            pub fn BaseType(comptime self: @This()) type {
                return switch (self) {
                    .@"1U8", .@"2U8", .@"3U8", .@"4U8" => u8,
                    .@"1I8", .@"2I8", .@"3I8", .@"4I8" => i8,
                    .@"1U16", .@"2U16", .@"3U16", .@"4U16" => u16,
                    .@"1I16", .@"2I16", .@"3I16", .@"4I16" => i16,
                    .@"1F16", .@"2F16", .@"3F16", .@"4F16" => f16,
                    .@"1U32", .@"2U32", .@"3U32", .@"4U32" => u32,
                    .@"1I32", .@"2I32", .@"3I32", .@"4I32" => i32,
                    .@"1F32", .@"2F32", .@"3F32", .@"4F32" => f32,
                };
            }

            /// Converts this GLSL format to Zig data type (vectors are interpreted as arrays)
            pub fn ToType(comptime self: @This()) type {
                return switch (self) {
                    .@"1U8", .@"1I8", .@"1F8", .@"1U16", .@"1I16", .@"1F16", .@"1U32", .@"1I32", .@"1F32" => self.BaseType(),
                    .@"2U8", .@"2I8", .@"2F8", .@"2U16", .@"2I16", .@"2F16", .@"2U32", .@"2I32", .@"2F32" => [2]self.BaseType(),
                    .@"3U8", .@"3I8", .@"3F8", .@"3U16", .@"3I16", .@"3F16", .@"3U32", .@"3I32", .@"3F32" => [3]self.BaseType(),
                    .@"4U8", .@"4I8", .@"4F8", .@"4U16", .@"4I16", .@"4F16", .@"4U32", .@"4I32", .@"4F32" => [4]self.BaseType(),
                };
            }

            /// Returns the raw size of this format data type in bytes
            pub fn sizeInBytes(comptime self: @This()) comptime_int {
                return switch (self) {
                    .@"1U8", .@"1I8", .@"1F8" => 1,
                    .@"2U8", .@"2I8", .@"2F8" => 2,
                    .@"3U8", .@"3I8", .@"3F8" => 3,
                    .@"4U8", .@"4I8", .@"4F8" => 4,
                    .@"1U16", .@"1I16", .@"1F16" => 2,
                    .@"2U16", .@"2I16", .@"2F16" => 4,
                    .@"3U16", .@"3I16", .@"3F16" => 6,
                    .@"4U16", .@"4I16", .@"4F16" => 8,
                    .@"1U32", .@"1I32", .@"1F32" => 4,
                    .@"2U32", .@"2I32", .@"2F32" => 8,
                    .@"3U32", .@"3I32", .@"3F32" => 12,
                    .@"4U32", .@"4I32", .@"4F32" => 16,
                };
            }
        };
    };
};

pub const VariableInstrumentation = struct {
    symbol: sema.Symbol,
    /// Multiple variables can be stored in the same storage
    offset: usize,
    stride: usize,

    pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
        self.symbol.deinit(allocator);
    }

    pub fn copy(self: @This(), allocator: std.mem.Allocator) !void {
        self.symbol = try self.symbol.copy(allocator);
    }
};
