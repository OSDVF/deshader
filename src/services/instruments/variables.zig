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

//! Variables "watching" implementation
const std = @import("std");

const analyzer = @import("glsl_analyzer");
const log = @import("common").log;
const debug = @import("../debug.zig");
const decls = @import("../../declarations.zig");
const frontend = @import("../frontend.zig");
const PivotThread = @import("pivot_thread.zig");
const Processor = @import("../processor.zig");
const sema = @import("../sema.zig");
const Step = @import("step.zig");

const String = []const u8;

//TODO now dumps from all threads. Implement thread selection
pub const id: Processor.Instrument.ID = 0xa1ab1e5;
pub const default_max_size = 32;
pub const default_max_frames = 3;
/// Name of the uniform array of integers with the length of `Controls.max_frames`. The array should have values from `Controls.dump_counters`.
pub const counters_name = Processor.templates.prefix ++ "dump_counters";

pub const tag = analyzer.parse.Tag.call;
pub const interface_format: Processor.OutputStorage.Location.Format = .@"4U32";

const another: u64 = 0xa1ab1e50;
pub const dependencies = &.{ Step.id, PivotThread.id };
/// Watches, locals, scopes
const storage_name = Processor.templates.prefix ++ "variables";

pub const Controls = struct {
    allocator: std.mem.Allocator,
    /// Maximum number of frames to dump. Frames are numbered from the innermost to the outermost.
    ///
    max_frames: usize = default_max_frames,
    /// A set of variable names to dump ("watch")
    filter: std.StringHashMapUnmanaged(void) = .empty,
    /// A list of global step IDs at which the variables dump is requested. Muse be kept in sync with `dump_counters`.
    /// Should have at maximum `max_frames` elements. Is applied in the `instrument` phase.
    dump_steps: std.AutoArrayHashMapUnmanaged(Step.T, void) = .empty,
    /// A list of step counter values at which the variables dump is requested. Must be kept in sync with `dump_steps`.
    /// Should have at maximum `max_frames` elements. Meant to be applied as uniform variable (array of uints).
    dump_counters: std.AutoArrayHashMapUnmanaged(Step.T, void) = .empty,
    storage_size: usize = default_max_size,

    pub fn frameIndex(self: *@This(), frame: debug.StackFrame.Id) ?usize {
        const index = self.dump_steps.getIndex(@intCast(frame.first())) orelse {
            log.err("Could not find step ID dump index for {}", .{frame});
            return null;
        };
        if (self.dump_counters.getIndex(@intCast(frame.second()))) |counter_i| if (counter_i != index) {
            log.err("Inconsistent step ID and counter: {d}-> {d}, {d}->{d}", .{ frame.first(), index, frame.second(), counter_i });
            return null;
        } else {
            log.err("Could not find step counter dump index for {}", .{frame});
            return null;
        };
        return index;
    }

    /// Returns true if the specification became dirty
    pub fn setDump(self: *@This(), step: Step.Responses.ReachedStep) !bool {
        const c = try self.dump_counters.getOrPut(self.allocator, step.counter);
        const s = try self.dump_steps.getOrPut(self.allocator, step.id);
        return !c.found_existing or !s.found_existing; // should be the same value
    }
};

pub const Scratch = struct {
    /// Step marker positions in code
    steps: std.AutoHashMapUnmanaged(Step.T, Processor.NodeId) = .empty,
};

pub const Responses = struct {
    // TODO precompute all the possible scopes once and reuse them?
    /// Variable scopes and smybols list corresponding to `Controls.dump_steps` and `Controls.dump_counters`
    dump: std.ArrayListUnmanaged(FunctionSnapshot) = .empty,
    /// Did all the variables fit into the storage or would it overflow
    fit: bool = true,
    /// The real storage available for variable readings per shader thread
    real_max_storage: usize = 0,
    storages_count: usize = 0,
    /// At least how many bytes were left unused after the instrument generated all the variables
    unused_storage: usize = 0,
};

/// Full snapshot of all variables visible from a certain point in a function.
/// The scopes are sorted bottom-up from the most nested one to the top-most one.
pub const FunctionSnapshot = std.ArrayListUnmanaged(sema.Scope.Snapshot);

/// Index into the global hit indication storage for the current thread
const BufferIndexer = struct {
    processor: *Processor,
    index: usize,

    pub fn format(
        self: @This(),
        comptime _: []const u8,
        _: std.fmt.FormatOptions,
        writer: anytype,
    ) !void {
        if (self.processor.outChannel(id).?.location == .buffer) switch (self.processor.config.stage_type) {
            .gl_vertex => if (self.processor.vulkan)
                try writer.print("[gl_VertexIndex*{d}]", .{self.index})
            else
                try writer.print("[gl_VertexID*{d}]", .{self.index}),
            .gl_tess_control => try writer.print("[gl_InvocationID*{d}]", .{self.index}),
            .gl_fragment, .gl_tess_evaluation, .gl_mesh, .gl_task, .gl_compute, .gl_geometry => //
            try writer.print("[" ++ Processor.templates.linear_thread_id ++ "*{d}]", .{self.index}),
            else => unreachable,
        } else try writer.print("[{d}]", .{self.index}); // TODO implement using multiple output storages (`another...`)
    }

    /// Create a copy with a new index
    pub fn i(self: @This(), index: usize) @This() {
        return @This(){
            .processor = self.processor,
            .index = index,
        };
    }
};

const MultiIndexer = struct {
    i: ?usize = null,
    /// The upper dimension indexer
    upper: ?*const MultiIndexer = null,

    pub fn format(
        self: @This(),
        comptime _: []const u8,
        _: std.fmt.FormatOptions,
        writer: anytype,
    ) !void {
        if (self.upper) |n| try writer.print("{}", .{n.*});
        if (self.i) |i| try writer.print("[{d}]", .{i});
    }
};

fn checkStorageSize(check: usize, max: usize, variable: String) bool {
    if (check > max) {
        log.debug("Not enough storage for {s}", .{variable});
        return false;
    }
    return true;
}

pub fn controls(channels: *Processor.ProgramChannels) ?*Controls {
    return channels.getControl(*Controls, id);
}

pub fn responses(channels: *Processor.ProgramChannels) ?*Responses {
    return channels.getResponse(*Responses, id);
}

fn writePrimitive(
    writer: *std.Io.Writer,
    variable: String,
    primitive: sema.Type.Normal.Primitive,
    m: ?*const MultiIndexer,
    b: *BufferIndexer,
    wrapped: bool,
) !void {
    const has_y = primitive.size_y > 0;
    const y_iter = if (has_y) primitive.size_y else 1;
    const has_x = primitive.size_x > 0;
    const x_iter = if (has_x) primitive.size_x else 1;

    for (0..x_iter) |x| {
        const x_indexer = MultiIndexer{
            .i = if (has_x) x else null,
            .upper = m,
        };
        for (0..y_iter) |y| {
            const y_indexer = MultiIndexer{
                .i = if (has_y) y else null,
                .upper = &x_indexer,
            };

            try writeComponent(writer, variable, primitive, y_indexer, b);

            if (wrapped) {
                if (y < y_iter - 1 or x < x_iter - 1) {
                    try writer.writeAll(",\n");
                }
            } else {
                try writer.writeAll(";\n");
            }
        }
    }
}

fn writeComponent(
    writer: *std.Io.Writer,
    variable: String,
    primitive: sema.Type.Normal.Primitive,
    m: MultiIndexer,
    b: *BufferIndexer,
) !void {
    defer b.index += 1;
    try writer.print(storage_name ++ "{} =", .{b});

    switch (primitive.data) {
        .bool => try writer.print("uint({s}{})", .{ variable, m }),

        .uint => try writer.print("{s}{}", .{ variable, m }),

        .int => try writer.print("uint({s}{})", .{ variable, m }),

        .int64_t => {
            try writer.print("unpackUint2x32(uint({s}{}))[0],", .{ variable, m });
            b.index += 1;
            try writer.print(storage_name ++ "{} =", .{b});
            try writer.print("unpackUint2x32(uint({s}{}))[1]", .{ variable, m });
        },

        .uint64_t => {
            try writer.print("unpackUint2x32({s}{}),", .{ variable, m });
            b.index += 1;
            try writer.print(storage_name ++ "{} =", .{b});
            try writer.print("unpackUint2x32({s}{})", .{ variable, m });
        },

        .float => try writer.print("floatBitsToUint({s}{})", .{
            variable, // var name
            m, // vector/matrix indexer
        }) // the data will be aligned to size of uint
        ,

        .double => {
            try writer.print("floatBitsToUint(unpackDouble2x32({s}{})[0]),", .{ variable, m });
            b.index += 1;
            try writer.print(storage_name ++ "{} =", .{b});
            try writer.print("floatBitsToUint(unpackDouble2x32({s}{})[1])", .{ variable, m });
        },
    }
}

/// Returns true if the variable write command was issued successfully.
/// Returns false if the storage is full and the variable could not be written.
fn writeVariable(
    writer: *std.Io.Writer,
    name: String,
    @"type": sema.Type,
    resp: *Responses,
    m: ?*const MultiIndexer,
    b: *BufferIndexer,
    wrapped: bool,
) !bool {
    switch (@"type") {
        .array => |array| {
            const dim = array.dim[0];
            const a_size = if (dim == 0) 1 else dim; // TODO what to do if the size is unknown?
            if (array.dim.len > 1) {
                for (0..a_size) |i| {
                    const a_indexer = MultiIndexer{ .i = i, .upper = m };
                    // Recurse into the array
                    if (!try writeVariable(writer, name, .{ .array = .{
                        .dim = array.dim[1..],
                        .type = array.type,
                    } }, resp, &a_indexer, b, wrapped)) {
                        return false;
                    }
                }
            } else for (0..a_size) |i| {
                const a_indexer = MultiIndexer{ .i = i, .upper = m };
                // Write the underlying type
                if (!try writeVariable(writer, name, .{ .normal = array.type }, resp, &a_indexer, b, wrapped)) {
                    return false;
                }

                if (wrapped) {
                    if (i < a_size - 1) {
                        try writer.writeAll(",\n");
                    }
                }
            }
        },

        .normal => |normal| switch (normal) {
            .primitive => |primitive| {
                const total = @max(primitive.size_x, 1) * @max(primitive.size_y, 1);
                if (!checkStorageSize(total, resp.unused_storage, name)) {
                    return false;
                }
                resp.unused_storage -= total;

                const indexer = MultiIndexer{ .upper = m };
                try writePrimitive(writer, name, primitive, &indexer, b, wrapped);
            },

            .image => {
                // Query image size and number of LOD levels
                if (!checkStorageSize(1, resp.unused_storage, name)) {
                    return false;
                }
                resp.unused_storage -= 1;

                try writer.print(storage_name ++ "{} = imageSize({s},0),\n", .{ b, name });
                b.index += 1;
            },

            .sampler => {
                // Query texture size and number of LOD levels

                if (!checkStorageSize(2, resp.unused_storage, name)) {
                    return false;
                }
                resp.unused_storage -= 2;

                try writer.print(storage_name ++ "{} = textureSize({s},0),\n", .{ b, name });
                b.index += 1;
                try writer.print(storage_name ++ "{} = textureQueryLevels({s})", .{ b, name });
                b.index += 1;
            },

            .@"struct" => {
                // TODO
            },

            .texture, .void => {},
        },
    }
    return true;
}

pub fn deinitStage(stage: *decls.types.Stage) anyerror!void {
    const s = frontend.Shader.Stage.fromOpaque(stage);
    if (s.state) |state| {
        if (state.channels.getControl(*Controls, id)) |c| {
            s.allocator.destroy(c);
        }
        if (state.channels.getResponse(*Responses, id)) |r| {
            s.allocator.destroy(r);
        }
    }
}

/// Process the scopes recorded in `instrument()` buttom-up and write the variables to the debug output channel
pub fn finally(processor: *Processor) anyerror!void {
    if (!processor.config.selected) return;

    const scratch = try processor.scratchVar(id, Scratch, Scratch{});
    defer {
        scratch.value_ptr.steps.deinit(processor.config.allocator);
        processor.config.allocator.destroy(scratch.value_ptr);
    }

    var b = BufferIndexer{
        .processor = processor,
        .index = 0,
    };
    const resp = responses(processor.config.program).?;
    const cont = controls(processor.config.program).?;
    for (resp.dump.items, 0..) |function_snapshot, frame_index| {
        // Iterate through the scopes recorded in `instrument()` which were requested to dump
        const step_node: Processor.NodeId = scratch.value_ptr.steps.get(cont.dump_steps.keys()[frame_index]) orelse continue;
        const step_span = processor.parsed.tree.nodeSpan(step_node);
        const call = analyzer.syntax.Call.tryExtract(processor.parsed.tree, step_node).?;
        const step = try Step.extractStep(processor, call);

        if (function_snapshot.items.len > 0) {
            const a = processor.arena.allocator();
            // does not need to be deinited when using processor arena
            var command = std.ArrayListUnmanaged(u8).empty;
            var command_writer: std.Io.Writer.Allocating = .fromArrayList(a, &command);
            const writer = &command_writer.writer;

            // The shader will write the variables from this scope if it was requested.
            // At the end each frame will be written at the correct point - checking the value of the step counter
            // and together they will form the whole snapshot from all scopes corresponding to a single "stop event".
            if (step.wrapped) |_| {
                try writer.print("((" ++ Step.step_counter ++ " == " ++ counters_name ++ "[{d}] - 1) ? (", .{frame_index});
            } else {
                try writer.print("if(" ++ Step.step_counter ++ " == " ++ counters_name ++ "[{d}] - 1) {{", .{frame_index});
            }
            writing: for (function_snapshot.items) |scope| {
                var it = scope.filtered.iterator();
                while (it.next()) |variable| {
                    if (!try writeVariable(writer, variable.key_ptr.*, variable.value_ptr.*, resp, null, &b, step.wrapped != null)) {
                        break :writing;
                    }
                }
            }
            if (step.wrapped) |_| {
                try writer.writeAll(") : 0,");
            } else {
                try writer.writeByte('}');
            }

            command = command_writer.toArrayList();
            try processor.insertHead(command.items, step_span.start);
            if (step.wrapped) |_| {
                try processor.insertTail(")", step_span.end, 0);
            }

            if (resp.unused_storage == 0) {
                break;
            }
        }
    }
}

fn getOrCreateControls(processor: *Processor) !Processor.VarResult(Controls) {
    return processor.controlVar(id, Controls, true, Controls{
        .allocator = processor.config.allocator,
    });
}

fn getOrCreateResponses(processor: *Processor) !Processor.VarResult(Responses) {
    return processor.responseVar(id, Responses, true, Responses{});
}

/// A "pre-pass" that fills the `dump` array with the snapshots of scopes
pub fn instrument(
    processor: *Processor,
    node: Processor.NodeId,
    _: ?*const decls.instrumentation.Expression,
    context: *Processor.TraverseContext,
) !void {
    if (!processor.config.selected) return;

    const tree = processor.parsed.tree;
    if (analyzer.syntax.Call.tryExtract(tree, node)) |call| {
        const name = call.get(.identifier, tree).?.text(processor.config.source, tree);
        if (std.mem.eql(u8, name, Step.step_identifier)) {
            const step = try Step.extractStep(processor, call);
            const cont = controls(processor.config.program).?;
            if (cont.dump_steps.getIndex(step.id)) |frame_index|
            // variables read is requested at this step
            {
                const resp = responses(processor.config.program).?;
                const scratch = try processor.scratchVar(id, Scratch, Scratch{});
                // enumerate and dump scopes and variables
                var function_snapshot = FunctionSnapshot.empty;

                var has_variables = false;
                var scope: ?*sema.Scope = context.scope;
                while (scope) |s| : (scope = s.parent) {
                    const snapshot = try s.toSnapshot(
                        processor.config.allocator,
                        cont.filter,
                    );
                    if (snapshot.filtered.count() > 0) {
                        has_variables = true;
                    }
                    try function_snapshot.append(processor.config.allocator, snapshot);
                }

                try resp.dump.ensureTotalCapacity(processor.config.allocator, frame_index + 1);
                if (resp.dump.items.len <= frame_index) resp.dump.items.len = frame_index + 1;
                resp.dump.items[frame_index] = function_snapshot;
                // map step ID to node ID
                try scratch.value_ptr.steps.put(processor.config.allocator, step.id, node);

                if (has_variables) {
                    context.instrumented = true;
                }
            }
        }
    }
}

fn isProgramWide(processor: *Processor) bool {
    return processor.outChannel(id).?.location == .buffer;
}

pub fn setup(processor: *Processor) anyerror!void {
    const stor = try processor.addStorage(
        id,
        .PreferBuffer,
        interface_format,
        if (processor.parsed.version >= 440 and processor.config.stage_type.isFragment())
            if (processor.outChannel(Step.id)) |s| s.location else null
        else
            null,
        1,
    );

    // controls and responses creation must be done after the storage creation for `isProgramWide()` to work
    const c = try getOrCreateControls(processor);
    const r = try getOrCreateResponses(processor);
    _ = try processor.scratchVar(id, Scratch, Scratch{});

    if (r.found_existing) {
        r.value_ptr.dump.clearRetainingCapacity();
    }
    const requested_size = c.value_ptr.storage_size;
    // TODO really figure out the real max storage size
    r.value_ptr.real_max_storage = requested_size;

    switch (stor.location) {
        .buffer => |buffer| {
            stor.size = requested_size * processor.threads_total;

            try processor.insertInterface(
                try processor.print(
                    \\layout(std430, binding={d}) restrict buffer DeshaderVariables {{
                ++ "uvec4 {s}[];\n" ++ //
                    \\}};
                    \\
                , .{
                    buffer.binding,
                    storage_name,
                }),
            );
            r.value_ptr.storages_count = 1;
            r.value_ptr.unused_storage = requested_size;
        },
        .interface => |location| {
            //TODO not tested, just a draft
            if (processor.config.stage_type.isFragment()) {
                if (processor.parsed.version >= 130) {
                    try processor.insertInterface(
                        try if (location.component != 0)
                            processor.print(
                                \\layout(location={d},component={d}) out uvec{d} {s}0;
                                \\
                            , .{ location.location, location.component, 4 - location.component, storage_name })
                        else
                            processor.print("layout(location={d}) out uvec4 {s};\n", .{ location.location, storage_name }),
                    );
                } // else gl_FragData is implicit
            } else {
                try processor.insertInterface(
                    try processor.print("layout(location={d}) out uvec4 " ++ storage_name ++ ";\n", .{location.location}),
                );
            }
            r.value_ptr.storages_count = 1;
            r.value_ptr.unused_storage = interface_format.sizeInBytes();

            const interface_size = processor.threads_total * interface_format.sizeInBytes();
            var remainig_result = std.math.sub(usize, requested_size, interface_size);
            if (remainig_result) |*remainig| { // create storages for the remaining requested data size
                stor.size = remainig.* * processor.threads_total;
                var i: usize = 0;
                while (remainig.* > 0) : (remainig.* -= interface_format.sizeInBytes()) {
                    defer i += 1;
                    const another_stor = try processor.addStorage(
                        another + i,
                        .PreferBuffer,
                        interface_format,
                        null,
                        null,
                    );
                    another_stor.size = blk: switch (another_stor.location) {
                        .interface => |interface| {
                            try processor.insertInterface(
                                try processor.print("layout(location={d}) out uvec4 {s}{d};\n", .{ interface.location, storage_name, i }),
                            );
                            r.value_ptr.unused_storage += interface_format.sizeInBytes();
                            break :blk interface_size;
                        },
                        .buffer => |buffer| {
                            try processor.insertInterface(try processor.print(
                                \\layout(std430, binding={d}) restrict buffer DeshaderVariables{d} {{
                            ++ "uvec4 " ++ storage_name ++ "{d}[];\n" ++ //
                                \\}};
                                \\
                            , .{
                                buffer.binding,
                                i,
                                i,
                            }));
                            r.value_ptr.unused_storage += remainig.*;
                            break :blk remainig.* * processor.threads_total;
                        },
                    };
                    r.value_ptr.storages_count += 1;
                }
            } else |_| {}
        },
    }

    try processor.insertUniform(try processor.print("uniform uint " ++ counters_name ++ "[{d}];\n", .{c.value_ptr.max_frames}));
}

/// External API for retrieving currently captured scopes
pub fn scopes(channels: *Processor.ProgramChannels, allocator: std.mem.Allocator, frame: debug.StackFrame.Id) ![]const debug.Scope {
    const c = controls(channels) orelse return frontend.Error.NoInstrumentation;
    const r = responses(channels) orelse return frontend.Error.NoInstrumentation;

    const index = c.frameIndex(frame) orelse return &.{};

    if (r.dump.items.len <= index) {
        log.err("Could not find step dump index {d} for frame {}", .{ index, frame });
        return &.{};
    }

    const snapshot = r.dump.items[index];

    var result = std.ArrayListUnmanaged(debug.Scope).empty;
    for (snapshot.items, 0..) |scope, scope_i| {
        try result.append(allocator, .{ // TODO parent function scopes
            .name = "Locals",
            .presentationHint = .{ .locals = {} },
            .expensive = !r.fit,
            .namedVariables = scope.filtered.count(),
            .variablesReference = .from(frame.second(), scope_i),
        });
    }

    return result.toOwnedSlice(allocator);
}

pub fn variables(allocator: std.mem.Allocator, shader: frontend.Running.Locator, scope: debug.Scope.VariablesReference) ![]const debug.Variable {
    const service = try shader.service();

    const stage = service.Shaders.all.get(shader.stage()) orelse return frontend.Error.NoInstrumentation;
    const state = &(stage.program.?.state orelse return frontend.Error.NoInstrumentation);

    const c = controls(&state.channels) orelse return frontend.Error.NoInstrumentation;
    const r = responses(&stage.program.?.state.?.channels) orelse return frontend.Error.NoInstrumentation;

    service.user_action = true;

    const index = c.dump_counters.getIndex(@intCast(scope.first())) orelse {
        log.err("Could not find step counter dump frame index for scope {}", .{scope});
        return &.{};
    };

    if (r.dump.items.len <= index) {
        log.err("Could not find step dump index {d} for scope {}", .{ index, scope });
        return &.{};
    }

    var result = std.ArrayListUnmanaged(debug.Variable).empty;
    const snapshot = r.dump.items[index];
    const s_scope = snapshot.items[scope.second()];

    for (s_scope.filtered.keys(), s_scope.filtered.values()) |name, t| {
        try result.append(allocator, .{
            .name = name,
            .type = try std.fmt.allocPrint(allocator, "{}", .{t}),
            .value = "",
            .variablesReference = 0,
        });
    }

    return result.toOwnedSlice(allocator);
}
