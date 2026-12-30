// Copyright (C) 2025  Ondřej Sabela
//
// SPDX-License-Identifier: LicenseRef-MITNC-1.1
// Rights-Reserved: TDM reserved under EU 2019/790 Art. 4(3), subject to LICENSE
//
// This file is part of Deshader and is licensed under the
// MIT + No Capture License (MITNC-1.1). See LICENSE.md for details.

const std = @import("std");

const common = @import("common");
const analyzer = @import("glsl_analyzer");
const decls = @import("../../declarations.zig");
const debug = @import("../debug.zig");
const Frontend = @import("../frontend.zig");
const log = common.log;
const Processor = @import("../processor.zig");
const sema = @import("../sema.zig");
const storage = @import("../storage.zig");

const PivotThread = @import("pivot_thread.zig");

const String = []const u8;
const ZString = [:0]const u8;

pub const Error = error{InvalidStep};

///! This instrument is used for stepping and breakpoint logic.
///! Basically all other instruments depend on this one.
pub var step_identifier: String = Processor.templates.prefix ++ "step_";
pub const guard_identifier: String = Processor.templates.prefix ++ "guard";
const stopped_identifier: String = Processor.templates.prefix ++ "stopped";
var warned_about_selection: bool = false;
pub const tag = analyzer.parse.Tag.call;
pub const id: Processor.Instrument.ID = 0x57e9;
pub const sync_id: Processor.OutputStorage.ID = 0x51c;

// Created in `preprocess` phase. Per-stage.
pub const Controls = struct {
    /// Step IDs
    breakpoints: std.AutoHashMapUnmanaged(T, void) = .empty,
    /// Index for the step counter to check for. Do not mismatch with step IDs.
    /// Set to non-null value to enable stepping.
    desired_step: ?T = null,
    /// Index for the step counter to check for.
    /// Same numbering as for `desired_step`, but is checked only on places with breakpoints.
    desired_bp: T = 0,
};

/// Client debugger state. Program-wide. Does not directly affect the instrumentation.
/// Created in `preprocess` phase.
pub const Responses = struct {
    /// If source stepping is ongoing, this is the global index of the currently reached step.
    /// Can be used for the purpose of advancing target step index with `desired_step = reached.counter + 1`.
    reached: ?ReachedStep = null,
    /// Uses service's allocator
    offsets: std.ArrayList(StepOffset) = .empty,

    /// Computes the part index and an offset into its `steps` array from the global step index returned by instrumented shader invocation.
    pub fn localStepOffset(self: *const @This(), global_step: usize) !StepOffset {
        for (0..self.offsets.items.len) |i| {
            const offset = self.offsets.items[self.offsets.items.len - 1 - i];
            if (global_step >= offset.offset) {
                if (offset.part.possible_steps == null) return error.NoInstrumentation;
                return offset;
            }
        }
        return Error.InvalidStep;
    }

    pub const LocalStep = struct {
        part: *Frontend.Shader.SourcePart,
        /// Source file step locator
        step: Frontend.Shader.SourcePart.Step,
    };
    pub fn localStep(self: *const @This(), global_step: T) !LocalStep {
        const offset = try self.localStepOffset(global_step);
        const steps = offset.part.possible_steps orelse return error.NoInstrumentation;

        return LocalStep{
            .part = offset.part,
            .step = steps.get(global_step - offset.offset),
        };
    }
    pub fn stoppedStage(self: *const @This()) !?*Frontend.Shader.Stage {
        if (self.reached) |r| {
            const local = try self.localStep(r.counter);
            return local.part.stage;
        }
        return null;
    }

    pub const ReachedStep = extern struct {
        /// The global step ID (used to identify the step in the space of all shader source codes).
        /// Number of the reached step in corresponding source part (can be found using `Responses.localStep(Responses.reached.id)`).
        id: T,
        /// Linear stage-local step counter (basically simulates instruction pointer)
        counter: T,

        pub fn toFrameId(self: @This()) debug.StackFrame.Id {
            return debug.StackFrame.Id.from(self.id, self.counter);
        }
    };
};

pub const StepOffset = struct {
    part: *Frontend.Shader.SourcePart,
    /// Offset of the step IDs array in respect to the global step ID space for this `SourcePart`
    offset: T,
};

/// The data type used for step counter and step IDs
pub const T = u32;
/// A step point is a call to a function named by the `Step.step_identifier` where the first argument is the global step ID and the second
/// optional argument is the wrapped expression
const StepPoint = struct {
    id: T,
    /// if the step is inside an expression, this is the part of the expression that should happen right after the step
    wrapped: ?analyzer.syntax.Expression,
};
const Guarded = std.AutoHashMapUnmanaged(Processor.NodeId, void);

/// Just advance
const step_advance = "i";
/// Check for condition
const step_if = "if_";
const hit_storage = Processor.templates.prefix ++ "global_hit_id";
/// The step counter is local to a stage but shared across all its threads and basically simulates logical "instruction" time.
pub const step_counter = Processor.templates.prefix ++ "step_counter";
pub const local_was_hit = Processor.templates.prefix ++ "was_hit";
/// One uint width buffer. Must be initialized to zero.
/// Should contain the first thread ID that did break the execution.
const sync_storage = Processor.templates.prefix ++ "global_sync";

const desired_bp = Processor.templates.prefix ++ "desired_bp";
const desired_step = Processor.templates.prefix ++ "desired_step";

/// Fetch the control variables for this stage's `Step` instrument
pub fn controls(channels: *Processor.StageChannels) ?*Controls {
    return channels.getControl(*Controls, id);
}

/// Desired global step **ID** (breakpoints are based on the step ID) uniform variable name for this stage
pub fn desiredBP(stage: decls.shaders.StageType) ZString {
    return switch (stage) {
        inline else => |s| desired_bp ++ "_" ++ comptime s.toString(),
    };
}

/// Desired local step counter (not the step ID) uniform variable name for this shader stage
pub fn desiredStep(stage: decls.shaders.StageType) ZString {
    return switch (stage) {
        inline else => |s| desired_step ++ "_" ++ comptime s.toString(),
    };
}

pub fn responses(channels: *Processor.ProgramChannels) ?*Responses {
    return channels.getResponse(*Responses, id);
}

fn guarded(processor: *Processor) !*Guarded {
    const gop = try processor.scratchVar(id, Guarded, Guarded.empty);
    return @ptrCast(@alignCast(gop.value_ptr));
}

//
//#region External interface
//
pub fn disableBreakpoints(service: *Frontend, stage_ref: Frontend.Shader.Stage.Ref) !void {
    const stage: *Frontend.Shader.Stage = service.Shaders.all.get(stage_ref) orelse return error.TargetNotFound;
    const state = stage.state orelse return Frontend.Error.NoInstrumentation;
    const c = controls(&state.channels) orelse return Frontend.Error.NoInstrumentation;

    service.user_action = true;

    c.desired_bp = std.math.maxInt(u32); // TODO shader uses u32. Would 64bit be a lot slower?
    stage.program.?.state.?.uniforms_dirty = true;
}

/// Continue to next breakpoint hit or the end of the shader
pub fn @"continue"(service: *Frontend, stage_ref: Frontend.Shader.Stage.Ref) !void {
    const stage = service.Shaders.all.get(stage_ref) orelse return storage.Error.TargetNotFound;
    const state = stage.state orelse return Frontend.Error.NoInstrumentation;

    const c = controls(&state.channels) orelse return Frontend.Error.NoInstrumentation;
    const r = responses(&stage.program.?.state.?.channels) orelse return Frontend.Error.NoInstrumentation;

    service.user_action = true;

    c.desired_bp = (if (r.reached) |s| s.counter else 0) +% 1;
    if (c.desired_step) |_| {
        c.desired_step = std.math.maxInt(u32);
    }

    stage.program.?.state.?.uniforms_dirty = true;
}

/// Increments or decrements the desired step (or also desired breakpoint) selector for the shader `stage_ref`.
pub fn advanceStepping(service: *Frontend, stage_ref: Frontend.Shader.Stage.Ref, comptime backwards: bool) !void {
    const stage = service.Shaders.all.get(stage_ref) orelse return storage.Error.TargetNotFound;
    const state = stage.state orelse return Frontend.Error.NoInstrumentation;

    const c = controls(&state.channels) orelse return Frontend.Error.NoInstrumentation;
    const r = responses(&stage.program.?.state.?.channels) orelse return Frontend.Error.NoInstrumentation;

    service.user_action = true;

    const current = if (r.reached) |s| s.counter else if (backwards) 1 else 0;
    const next = if (backwards) current -% 1 else current +% 1;

    if (c.desired_step == null) {
        stage.invalidate();
    }

    c.desired_step = next; //TODO numeric limits
    c.desired_bp = next;

    stage.program.?.state.?.uniforms_dirty = true;
}

pub fn disableStepping(service: *Frontend, stage_ref: Frontend.Shader.Stage.Ref) !void {
    const stage = service.Shaders.all.get(stage_ref) orelse return storage.Error.TargetNotFound;
    const state = stage.state orelse return Frontend.Error.NoInstrumentation;

    const c = controls(&state.channels) orelse return Frontend.Error.NoInstrumentation;

    service.user_action = true;

    if (c.desired_step) {
        c.desired_step = null;
        stage.invalidate();
    }
}

pub fn pause(service: *Frontend, stage_ref: Frontend.Shader.Stage.Ref) !void {
    // set all the desired steps and breakpoints to 0
    const stage = service.Shaders.all.get(stage_ref) orelse return storage.Error.TargetNotFound;
    const state = stage.state orelse return Frontend.Error.NoInstrumentation;

    const c = controls(&state.channels) orelse return Frontend.Error.NoInstrumentation;

    service.user_action = true;

    if (c.desired_step == null) {
        stage.invalidate();
    }

    c.desired_step = 0;
    c.desired_bp = 0;

    stage.program.?.state.?.uniforms_dirty = true;
}
//#endregion

//
//#region Instrumentation primitives/helpers
//

/// Index into the global hit indication storage for the current thread
fn bufferIndexer(processor: *Processor, comptime component: String) String {
    return if (processor.outChannel(id).?.location == .buffer) switch (processor.config.stage_type) {
        .gl_vertex => if (processor.vulkan)
            "[gl_VertexIndex/2][(gl_VertexIndex%2)*2+" ++ component ++ "]"
        else
            "[gl_VertexID/2][(gl_VertexID%2)*2+" ++ component ++ "]",
        .gl_tess_control => "[gl_InvocationID/2*][(gl_InvocationID%2)*2+" ++ component ++ "]",
        .gl_fragment, .gl_tess_evaluation, .gl_mesh, .gl_task, .gl_compute, .gl_geometry => //
        "[" ++ Processor.templates.linear_thread_id ++ "/2][(" ++ Processor.templates.linear_thread_id ++ "%2)*2+" ++ component ++ "]",
        // zlinter-disable-next-line require_exhaustive_enum_switch
        else => unreachable,
    } else "[" ++ component ++ "]";
}

fn checkAndHit(
    processor: *Processor,
    step_id: usize,
    comptime options: struct { cond: String, ret: String },
    cond_args: anytype,
    ret_args: anytype,
) !String {
    const cond = options.cond;
    const ret = options.ret;
    return try processor.print(
        "{s}{s}({d}, " ++ (if (cond.len > 0) cond ++ "," else "") ++ ret ++ ")",
        .{
            step_identifier, if (cond.len > 0) step_if else "", step_id + 1,
            // step hit records are 1-based, 0 is reserved for no hit
        } ++ cond_args ++ ret_args,
    );
}

pub fn extractStep(processor: *Processor, call: analyzer.syntax.Call) !StepPoint {
    const step_args: analyzer.syntax.ArgumentsList = call.get(.arguments, processor.parsed.tree) orelse return Error.InvalidStep;
    var args_it = step_args.iterator();

    const step_arg: analyzer.syntax.Argument = args_it.next(processor.parsed.tree) orelse return Error.InvalidStep; // get the first argument
    // extract the expression node construct from the argument
    const step_arg_expr: analyzer.syntax.Expression = step_arg.get(.expression, processor.parsed.tree) orelse return Error.InvalidStep;

    const step_id = try std.fmt.parseInt(T, processor.parsed.tree.nodeSpan(step_arg_expr.node).text(processor.config.source), 0);
    const expr = if (args_it.next(processor.parsed.tree)) |arg|
        arg.get(.expression, processor.parsed.tree)
    else
        null;

    return StepPoint{
        .id = step_id,
        .wrapped = expr,
    };
}

/// Inserts a guard to break the function `func` if a step or breakpoint was hit already. Should be inserted after a call to any user function.
pub fn guard(
    processor: *Processor,
    is_void: bool,
    func: Processor.Processor.TraverseContext.Function,
    pos: usize,
    context: *Processor.TraverseContext,
) !void {
    if (is_void) {
        try processor.insertTail(guard_identifier ++ "()", pos, 0);
    } else {
        const constructor = if (context.scope.visibleType(func.return_type)) |user_type|
            try generateConstructor(processor, user_type, context)
        else
            "0";

        try processor.insertTail(try processor.print(guard_identifier ++ "({s}({s}))", .{ func.return_type, constructor }), pos, 0);
    }
}

fn generateConstructor(processor: *Processor, user_type: sema.Scope.Fields, context: *Processor.TraverseContext) !String {
    var constructor = std.ArrayList(u8).empty;
    errdefer constructor.deinit(processor.config.allocator);
    var constructor_writer: std.Io.Writer.Allocating = .fromArrayList(processor.config.allocator, &constructor);
    errdefer constructor_writer.deinit();
    const writer = &constructor_writer.writer;

    const fields = user_type.values();
    for (fields, 0..) |field, i| {
        // generate constructor for the struct
        try writeConstructor(writer, field, context);
        if (i < fields.len - 1) {
            try writer.writeByte(',');
        }
    }
    constructor = constructor_writer.toArrayList();
    return constructor.toOwnedSlice(processor.arena.allocator());
}

fn writeConstructor(writer: anytype, t: sema.Symbol.Type, context: *Processor.TraverseContext) !void {
    switch (t) {
        .basic => |basic| {
            try writer.writeAll(basic);
            try writer.writeByte('(');
            if (context.scope.visibleType(basic)) |user_type| {
                const fields = user_type.values();
                for (fields, 0..) |field, i| {
                    try writeConstructor(writer, field, context);
                    if (i < fields.len - 1) {
                        try writer.writeByte(',');
                    }
                }
            } else {
                try writer.writeByte('0');
            }
            try writer.writeByte(')');
        },
        .array => |array| {
            try writer.writeAll(array.base);
            for (array.dim) |dim| {
                try writer.print("[{d}]", .{dim});
            }
            try writer.writeByte('(');
            for (0..array.dim[0]) |i| {
                try writeConstructor(writer, if (array.dim.len > 1) .{ .array = .{
                    .base = array.base,
                    .dim = array.dim[1..],
                } } else .{
                    .basic = array.base,
                }, context);
                if (i < array.dim[0] - 1) {
                    try writer.writeByte(',');
                }
            }
            try writer.writeByte(')');
        },
    }
}

/// Increment the virutal step counter (a simulation of instruction counter) and break if the target step is reached.
fn advanceAndCheck(
    processor: *Processor,
    step_id: usize,
    context: *Processor.TraverseContext,
    options: struct { is_void: bool, has_bp: bool },
) !String {
    const is_void = options.is_void;
    const has_bp = options.has_bp;
    const bp_cond = "(" ++ step_counter ++ ">={s})";
    const return_init = "{s}({s})";
    return // TODO initialize the empty return type
    if (has_bp)
        if (is_void)
            checkAndHit(processor, step_id, .{ .cond = bp_cond, .ret = "" }, .{desiredBP(processor.config.stage_type)}, .{})
        else
            checkAndHit(
                processor,
                step_id,
                .{ .cond = bp_cond, .ret = return_init },
                .{desiredBP(processor.config.stage_type)},
                if (context.scope.visibleType(context.function.?.return_type)) |t|
                    .{ context.function.?.return_type, try generateConstructor(processor, t, context) }
                else
                    .{ context.function.?.return_type, "0" },
            )
    else if (is_void)
        checkAndHit(processor, step_id, .{ .cond = "", .ret = "" }, .{}, .{})
    else
        checkAndHit(
            processor,
            step_id,
            .{ .cond = "", .ret = return_init },
            .{},
            if (context.scope.visibleType(context.function.?.return_type)) |t|
                .{ context.function.?.return_type, try generateConstructor(processor, t, context) }
            else
                .{ context.function.?.return_type, "0" },
        );
}

/// Recursively add the functionality: break the caller function after a call to a function with the `name`
pub fn addGuardsRecursive(
    processor: *Processor,
    func: Processor.TraverseContext.Function,
    context: *Processor.TraverseContext,
) !usize {
    const tree = processor.parsed.tree;
    const source = processor.config.source;
    // find references (function calls) to this function
    const calls = processor.parsed.calls.get(func.name) orelse return 0; // skip if the function is never called
    const g = try guarded(processor);
    var processed: usize = calls.count();

    for (calls.keys()) |node| { // it is a .call AST node
        if (g.contains(node)) continue;
        try g.put(processor.config.allocator, node, {});
        //const call = analyzer.syntax.Call.tryExtract(tree, node) orelse return Error.InvalidTree;
        var innermost_statement_span: ?analyzer.parse.Span = null;
        var in_condition_list = false;

        var branches = std.ArrayList(Processor.NodeId).empty;
        defer branches.deinit(processor.config.allocator);

        // walk up the tree bottom-up to find the caller function and innermost statement
        var parent: ?@TypeOf(tree.root) = tree.parent(node);
        while (parent) |current| : (parent = tree.parent(current)) {
            switch (tree.tag(current)) {
                .function_declaration => { // at this point all the "branches" where the code after the call could continue are found
                    if (innermost_statement_span) |statement| {
                        const parent_func = try Processor.extractFunction(tree, current, source);
                        const is_parent_void = std.mem.eql(u8, parent_func.return_type, "void");
                        if (branches.items.len > 0) {
                            for (branches.items) |branch| {
                                if (!g.contains(branch)) {
                                    try guard(processor, is_parent_void, parent_func, branch, context);
                                    try g.put(processor.config.allocator, branch, {});
                                }
                            }
                        } else try guard(processor, is_parent_void, parent_func, statement.end, context);

                        processed += try addGuardsRecursive(processor, parent_func, context);
                        return processed;
                    } else {
                        log.err("Function call to {s} node {d} has no innermost statement", .{ func.name, node });
                    }
                },
                .block => {
                    if (innermost_statement_span == null) {
                        innermost_statement_span = tree.nodeSpan(tree.children(current).start);
                    }
                },
                .statement => {
                    if (innermost_statement_span == null) {
                        const children = tree.children(current);
                        switch (tree.tag(children.start)) {
                            .keyword_for, .keyword_while, .keyword_do => {
                                for (children.start + 1..children.end) |child| {
                                    if (tree.tag(child) == .block) {
                                        innermost_statement_span = tree.nodeSpan(@intCast(child));
                                    }
                                }
                            },
                            else => innermost_statement_span = tree.nodeSpan(current),
                        }
                    }
                },
                .declaration => {
                    if (innermost_statement_span == null) {
                        innermost_statement_span = tree.nodeSpan(current);
                    }
                },
                .condition_list => {
                    in_condition_list = true;
                },
                .call => if (analyzer.syntax.Call.tryExtract(tree, current)) |call|
                    if (call.get(.identifier, tree)) |identifier| if (processor.functions.get(identifier.text(source, tree))) |decl_node| {
                        // write the guard to body of the wraping function
                        if (analyzer.syntax.FunctionDeclaration.tryExtract(tree, decl_node)) |declaration| {
                            const block_start = tree.nodeSpanExtreme(declaration.get(.block, tree).?.node, .start);
                            try branches.append(processor.config.allocator, block_start + 1);
                        }
                    },
                .if_branch => {
                    if (innermost_statement_span == null and in_condition_list) {
                        const statement = tree.parent(current) orelse {
                            log.err("If branch node {d} has no parent", .{current});
                            continue;
                        };
                        const children = tree.children(statement);
                        for (children.start..children.end) |branch| {
                            switch (tree.tag(branch)) {
                                .if_branch, .else_branch => {
                                    // write guards to every branch
                                    const branch_children = tree.children(branch);
                                    for (branch_children.start..branch_children.end) |child| {
                                        switch (tree.tag(child)) {
                                            .block, .statement => {
                                                // add guard into each branch
                                                const block_start = tree.nodeSpanExtreme(@intCast(child), .start);
                                                try branches.append(
                                                    processor.config.allocator,
                                                    block_start + @as(u32, if (source[block_start] == '{') 1 else 0),
                                                );
                                            },
                                            else => {},
                                        }
                                    }
                                },
                                else => {},
                            }
                        }
                        // add guard after the last branch
                        try branches.append(processor.config.allocator, tree.nodeSpanExtreme(@intCast(statement), .end));
                    }
                },
                .file => {
                    log.err("No usable parent function found for call to {s} at offset {d}", .{ func.name, tree.nodeSpan(node).start });
                },
                else => {}, // continue up
            }
        }
    }
    return processed;
}

/// Traverse the tree bottom-up to find the function at this scope
fn findParentFunc(tree: analyzer.parse.Tree, node: Processor.NodeId) analyzer.syntax.FunctionDeclaration {
    var current = node;
    while (current < tree.nodes.len) : (current = tree.parent(node)) {
        switch (tree.tag(current)) {
            .function_declaration => {
                return analyzer.syntax.FunctionDeclaration.tryExtract(tree, current);
            },
            else => {
                // Just continue up
            },
        }
    }
}
//#endregion

//
//#region Instrumentation frontend interfaces
//
pub fn deinitStage(stage: *decls.types.Stage) anyerror!void {
    const s = Frontend.Shader.Stage.fromOpaque(stage);
    if (s.state) |state| if (controls(&state.channels)) |c| {
        defer c.breakpoints.deinit(s.allocator);
        s.allocator.destroy(c);
        std.debug.assert(state.channels.controls.swapRemove(id));
    };
    if (s.program.?.state) |*state| {
        var channels = &state.channels;
        if (responses(channels)) |r| {
            defer r.offsets.deinit(s.allocator);
            s.allocator.destroy(r);
            std.debug.assert(channels.responses.swapRemove(id));
        }
    }
}

/// Formatter for inserting the step counter into a string
const StepStorageName = struct {
    processor: *Processor,
    pub fn format(self: @This(), comptime _: []const u8, _: std.fmt.FormatOptions, writer: anytype) !void {
        const step_storage = self.processor.outChannel(id).?;
        switch (step_storage.location) {
            .buffer => try writer.writeAll(hit_storage),
            .interface => |i| if (self.processor.parsed.version >= 130 or !self.processor.config.stage_type.isFragment()) //
            {
                try writer.writeAll(hit_storage); // will be the step counter
            } else {
                try writer.print("gl_FragData[{d}]", .{i.location});
            },
        }
    }
};

pub fn constructors(processor: *Processor, main: Processor.NodeId) anyerror!void {
    const body = processor.parsed.tree.nodeSpanExtreme(main, .start) + 1;

    // Insert a check if any previous shader stage did not break already
    try processor.insertHead(try processor.print("if (" ++ sync_storage ++ " != 0 && " ++ sync_storage ++ " != {d}u) return;", .{
        processor.config.stage_order.index + 1,
    }), body);
}

pub fn renewProgram(program: *decls.instrumentation.Program) anyerror!void {
    const p = Frontend.Shader.Program.fromOpaque(program);
    if (p.state) |*state| {
        if (responses(&state.channels)) |r| {
            r.offsets.clearRetainingCapacity();
        }
    }
}

pub fn renewStage(stage: *decls.types.Stage) anyerror!void {
    const s = Frontend.Shader.Stage.fromOpaque(stage);
    if (s.state) |state| if (controls(&state.channels)) |c| {
        c.breakpoints.clearRetainingCapacity();
    };
}

/// Creates a buffer for outputting the index of breakpoint which each thread has hit
/// For some shader stages, it also creates thread indexer variable `global_id`
pub fn setup(processor: *Processor) anyerror!void {
    const step_storage = try processor.addStorage(
        id,
        .prefer_buffer,
        .@"2U32",
        null,
        null,
    );
    // make the storage fir threads from all stages
    step_storage.size = @max(step_storage.size, processor.threads_total * @sizeOf(Responses.ReachedStep));
    step_storage.zero = true;

    if (processor.config.support.buffers) {
        const sync = try processor.addStorage(sync_id, .buffer, .@"1U32", null, null);
        sync.size = @sizeOf(u32);
        sync.zero = true;
        if (common.logging.std_options.log_level != .debug) {
            sync.lazy = true;
        }
        // Declare just the hit synchronisation variable and rely on atomic operations
        // https://stackoverflow.com/questions/56340333/glsl-about-coherent-qualifier
        try processor.insertInterface(try processor.print(
            \\layout(std430, binding={d}) restrict coherent buffer DeshaderSync {{
        ++ "uint " ++ sync_storage ++ ";\n" ++ // the index of stage + 1 that hit a step
            \\}};
            \\
        , .{
            sync.location.buffer.binding,
        }));
    } else if (processor.config.stage_type.isFragment() and !warned_about_selection) {
        warned_about_selection = true;
        log.warn("Fragment shaders threads cannot be efficiently selected without storage buffer support", .{});
    }

    const storage_name = StepStorageName{ .processor = processor };

    switch (step_storage.location) {
        // -- Beware of spaces --
        .buffer => |buffer| {
            // Declare the global hit storage
            try processor.insertInterface(try processor.print(
                \\layout(std140, binding={d}) restrict writeonly buffer DeshaderStepping {{
            ++ "uvec4 " ++ hit_storage ++ "[];\n" ++
                \\}};
                \\
            ++ "uint " ++ step_counter ++ "=0u;\n" //
            ++ "bool " ++ local_was_hit ++ "=false;\n", .{
                buffer.binding,
            }));
        },
        .interface => |location| {
            try processor.insertInterface( //
                "uint " ++ step_counter ++ "=0u;\n" //
                ++ "bool " ++ local_was_hit ++ "=false;\n");

            if (processor.parsed.version >= 130 or !processor.config.stage_type.isFragment()) {
                try processor.insertInterface(if (processor.parsed.version >= 440) //TODO or check for ARB_enhanced_layouts support
                    try processor.print(
                        \\layout(location={d},component={d}) out
                    ++ " uvec2 {};\n" //
                    , .{ location.location, location.component, storage_name })
                else
                    try processor.print(
                        \\layout(location={d}) out
                    ++ " uvec2 {};\n" //
                    , .{ location.location, storage_name }));
            }
            // else gl_FragData is implicit
        },
    }

    // step and bp selector uniforms
    try processor.insertUniform(try processor.print("uniform uint {s};\n", .{desiredStep(processor.config.stage_type)}));
    try processor.insertUniform(try processor.print("uniform uint {s};\n", .{desiredBP(processor.config.stage_type)}));

    const i = Processor.templates.prefix ++ "id";
    try processor.insertFunction(try processor.print("void " ++ stopped_identifier ++ "(uint " ++ i ++ ") {{" ++
        local_was_hit ++ "=true;" ++
        sync_storage ++ "={d}u;" ++
        "{}{s}=" ++ i ++ ";" ++
        "{}{s}=" ++ step_counter ++ ";" ++
        \\}}
    , .{
        processor.config.stage_order.index + 1, //0 reserved for no hit
        // Store the global step ID as the first component and the step counter as the second component
        storage_name,
        bufferIndexer(processor, "0"),
        storage_name,
        bufferIndexer(processor, "1"),
    }));

    // #define guard, step adnvance and check macros (for better insturmented code readability)
    try processor.insertDirective("#define " ++ guard_identifier ++ "(ret) if(" ++ local_was_hit ++ ") {" ++
        \\ return ret;
    ++ "}\n");
    try processor.insertDirective(try processor.print(
        "#define {s}{s} (" ++ step_counter ++ "++)\n",
        .{ step_identifier, step_advance },
    ));

    const discard = "if(" ++ Processor.templates.linear_thread_id ++ " + 1 ==" ++ // optimization, but do it only if this is not the selected thread,
        // because it could ruin other instruments, such as stack trace creation
        comptime PivotThread.selector(.gl_fragment) ++ ") return ret; else discard";

    try processor.insertDirective(try processor.print(
        "#define {s}{s}(id, cond, ret) if((" ++ step_counter ++ ">={s}) || cond )" ++
            "{{" ++
            stopped_identifier ++ "(id);" ++
            "{s};}}else " ++
            step_counter ++ "++;\n",
        .{
            step_identifier,
            step_if,
            desiredStep(processor.config.stage_type),
            if (processor.config.stage_type.isFragment()) discard else "return ret",
        },
    ));

    try processor.insertDirective(try processor.print(
        "#define {s}(id, ret) if(" ++ step_counter ++ ">={s})" ++
            "{{" ++
            stopped_identifier ++ "(id);" ++
            "{s};}}else " ++
            step_counter ++ "++;\n",
        .{
            step_identifier,
            desiredStep(processor.config.stage_type),
            if (processor.config.stage_type.isFragment()) discard else "return ret",
        },
    ));
}

pub fn finally(processor: *Processor) anyerror!void {
    const g = try guarded(processor);
    g.deinit(processor.config.allocator);
    processor.config.allocator.destroy(g);
}

/// Adds "source code stepping" instrumentation to the given source code
pub fn instrument(
    processor: *Processor,
    node: Processor.NodeId,
    _: ?*const decls.instrumentation.Expression,
    context: *Processor.TraverseContext,
) anyerror!void {
    const c = controls(processor.config.stage).?;
    const tree = processor.parsed.tree;
    const source = processor.config.source;
    if (analyzer.syntax.Call.tryExtract(tree, node)) |call_ex| {
        const name = call_ex.get(.identifier, tree).?.text(source, tree);
        // _step_(id, ?wrapped_code)
        if (std.mem.eql(u8, name, step_identifier)) {
            var span = tree.nodeSpan(node);
            const context_func = context.function orelse return Error.InvalidStep;
            const step = try extractStep(processor, call_ex);

            // Apply the step/breakpoint instrumentation
            const parent_is_void = std.mem.eql(u8, context_func.return_type, "void");
            const has_breakpoint = c.breakpoints.contains(step.id);

            // Emit step hit => write to the output debug buffer and return
            if (controls(processor.config.stage).?.desired_step != null or has_breakpoint) {
                // insert the step's check'n'break
                try context.inserts.insertTail(
                    try advanceAndCheck(processor, step.id, context, .{ .is_void = parent_is_void, .has_bp = has_breakpoint }),
                    span.start,
                    span.length(),
                );
            } else {
                // just advance the step counter
                try context.inserts.insertTail(
                    try processor.print("{s}{s}{s}{s}", .{
                        step_identifier,                                         step_advance,
                        // not wrapped in expression
                        if (context.inserts == &processor.inserts) ";" else ",", if (step.wrapped) |w| tree.nodeSpan(w.node).text(source) else "",
                    }),
                    span.start,
                    span.length(),
                );
            }

            // generate: break the execution after returning from a function if something was hit
            if (processor.config.stage_type.isFragment()) {
                _ = try addGuardsRecursive(processor, context_func, context);
            }
            // fragment shaders can use `discard`
            context.instrumented = true;
        }
    }
}

//#endregion

/// Instrumentation preprocessing
/// TODO relies on the result being empty
pub fn preprocess(processor: *Processor, source_parts: []*Frontend.Shader.SourcePart, result: *std.ArrayList(u8)) anyerror!void {
    const c = try processor.controlVar(id, Controls, false, Controls{});
    const r = try processor.responseVar(id, Responses, true, Responses{});

    // The id of the first step for each part
    var step_id_offset: T = if (r.value_ptr.*.offsets.getLastOrNull()) |last|
        @intCast(last.offset + (try last.part.possibleSteps()).len)
    else
        0;
    for (source_parts) |part| {
        try r.value_ptr.*.offsets.append(processor.config.allocator, StepOffset{
            .part = part,
            .offset = step_id_offset,
        });
        var it = part.step_breakpoints.keyIterator();
        while (it.next()) |b| {
            // report that breakpoints are pending
            try c.value_ptr.*.breakpoints.put(processor.config.allocator, b.* + step_id_offset, {});
        }

        step_id_offset += @intCast(try preprocessPart(part, step_id_offset, result, processor.config.allocator));
    }
}

/// Fill `marked` with the insturmented version of the source part
/// Returns the number of steps in the part
fn preprocessPart(
    part: *Frontend.Shader.SourcePart,
    step_offset: usize,
    marked: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
) !usize {
    const part_steps = try part.possibleSteps();
    const part_source = part.getSource().?;
    var prev_offset: usize = 0;

    for (part_steps.items(.offset), part_steps.items(.wrap_next), 0..) |offset, wrap, index| {
        // insert the previous part
        try marked.appendSlice(allocator, part_source[prev_offset..offset]);

        const eol = std.mem.findScalar(u8, part_source[offset..], '\n') orelse part_source.len;
        const line = part_source[offset..][0..eol];

        if (parsePragmaDeshader(line)) { //ignore pragma deshader (hide Deshader from the API)
            //TODO also hide #pragma deshader before the first step
            prev_offset += line.len + 1;
        } else {
            // insert the marker _step_(id, wrapped_code) into the line
            const global_id = step_offset + index;
            var marked_writer: std.Io.Writer.Allocating = .fromArrayList(allocator, marked);
            const writer = &marked_writer.writer;
            if (wrap > 0) {
                try writer.print(" {s}({d},{s}) ", .{ step_identifier, global_id, part_source[offset .. offset + wrap] });
            } else {
                // note the spaces
                try writer.print(" {s}({d}) ", .{ step_identifier, global_id });
            }
            marked.* = marked_writer.toArrayList();
            prev_offset = offset + wrap;
        }
    }

    // Insert rest of the source
    try marked.appendSlice(allocator, part_source[prev_offset..]);
    return part_steps.len;
}

/// `SourcePart.breakpoints` already contains all breakpoints inserted by pragmas, so the pragmas should be skipped
fn parsePragmaDeshader(line: String) bool {
    if (analyzer.parse.parsePreprocessorDirective(line)) |directive| {
        switch (directive) {
            .pragma => |pragma| {
                if (std.mem.eql(u8, line[pragma.name.start..pragma.name.end], "deshader")) {
                    return true;
                }
            },
            else => {},
        }
    }
    return false;
}
