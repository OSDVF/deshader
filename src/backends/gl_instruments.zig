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

//! Instrument Clients implementation for OpenGL backend

const std = @import("std");

const backend = @import("gl.zig");
const decls = @import("../declarations/instrumentation.zig");
const debug = @import("../services/debug.zig");
const frontend = @import("../services/frontend.zig");
const gl = @import("gl");
const instruments = @import("../services/instruments.zig");
const log = @import("common").log;

/// Processes the output from the `Step` instrument - the stepping and breakpoints logic.
pub const Step = struct {
    const id = instruments.Step.id;

    pub fn onBeforeDraw(_: *frontend, instrumentation: decls.Result) anyerror!void {
        // Update uniforms
        const program = frontend.Shader.Program.fromOpaque(instrumentation.program);
        const p_state = &(program.state orelse return error.NoInstrumentation);
        if (p_state.uniforms_dirty) for (program.stages.values()) |stage| {
            if (!stage.selected) continue;
            const state = stage.state orelse continue;
            if (instruments.Step.controls(&state.channels)) |controls| {
                if (controls.desired_step) |desired_step| {
                    setUniforms(stage, desired_step, controls.desired_bp);
                }
            }
        };
        if (instruments.Step.responses(&p_state.channels)) |responses| {
            responses.reached = null;
        }
    }

    pub fn onRestore(_: *frontend, program: *decls.Program) anyerror!void {
        const p = frontend.Shader.Program.fromOpaque(program);
        for (p.stages.values()) |stage|
            if (stage.selected)
                if (stage.state) |state| if (instruments.Step.controls(&state.channels)) |controls| if (controls.desired_step) |_|
                    if (instruments.Step.responses(&p.state.?.channels)) |responses| if (responses.reached) |_|
                        setUniforms(stage, std.math.maxInt(u32), std.math.maxInt(u32));
    }

    pub fn onResult(
        service: *frontend,
        instrumentation: decls.Result,
        readbacks: *const std.AutoArrayHashMapUnmanaged(decls.ReadbackId, decls.Readback),
        _: *const decls.PlatformParamsGL,
    ) anyerror!void {
        const program = frontend.Shader.Program.fromOpaque(instrumentation.program);
        const p_state = &program.state.?;

        // Debug adapter Breakpoint IDs
        var bp_hit_ids = std.AutoArrayHashMapUnmanaged(usize, void){};
        defer bp_hit_ids.deinit(service.allocator);

        var reached_local: ?usize = null;
        var reached_stage: ?frontend.Shader.Stage.Ref = null;

        // Retrieve the hit storage
        if (readbacks.get(instruments.Step.id)) |readback|
            if (instruments.Step.responses(&p_state.channels)) |responses| {
                //responses.reached = null;
                const threads_hits = std.mem.bytesAsSlice(
                    instruments.Step.Responses.ReachedStep,
                    readback.data,
                );
                // Scan for hits
                var min_id: instruments.Step.T = std.math.maxInt(instruments.Step.T);
                var min_counter: instruments.Step.T = std.math.maxInt(instruments.Step.T);
                var min_thread: usize = std.math.maxInt(u32);
                var min_stage: ?*frontend.Shader.Stage = null;
                for (0.., threads_hits) |thread, hit| {
                    if (hit.id > 0) { // 1-based (0 means no hit)
                        const step_counter_i = hit.counter;
                        // The index within the global step number space
                        const step_global_i = hit.id - 1;
                        // find the corresponding local step for SourcePart
                        const offset = try responses.localStepOffset(step_global_i);
                        const local = step_global_i - offset.offset;

                        if (offset.part.step_breakpoints.get(local)) |global_bp_id|
                            _ = try bp_hit_ids.getOrPut(service.allocator, global_bp_id);

                        const selected_thread = try offset.part.stage.pvotThreadLinear();

                        if (thread == selected_thread and offset.part.stage.selected) {
                            responses.reached = .{
                                .id = step_global_i,
                                .counter = step_counter_i,
                            };
                            log.debug("Selected thread reached step counter {d} ID {d}", .{ step_counter_i, step_global_i });
                            reached_local = local;
                            reached_stage = offset.part.stage.ref;
                        }
                        if (step_counter_i <= min_counter) {
                            min_id = step_global_i;
                            min_counter = step_counter_i;
                            min_thread = thread;
                            min_stage = offset.part.stage;
                        }
                    }
                }

                if (responses.reached == null) if (min_stage) |s| {
                    // Some step was reached in different than the selected thread
                    // When this occurs, the stop is reported for the thread with the lowest linear ID that has reached a step
                    // TODO make this comnfigurable
                    responses.reached = .{ .counter = min_counter, .id = min_id };
                    reached_stage = s.ref;
                    log.debug("Reached step {d} ID {d} in stage {}", .{ min_counter, min_id, s.ref });
                    // TODO is selecting the thread automatically bad?
                    try s.setPivotLinear(min_thread);
                };

                if (bp_hit_ids.count() > 0) {
                    const running = try frontend.Running.Locator.from(service, reached_stage orelse {
                        log.err("No stage reached", .{});
                        return;
                    });
                    try backend.eventBreak(.{
                        .stopOnBreakpoint = .{
                            .shader = running.impl, // TODO send hit ids with some smart way to free them after sending
                        },
                    });
                } else if (reached_local) |reached_step| { // There was no breakpoint at this step, so the event is "stepping"
                    const running = try frontend.Running.Locator.from(service, reached_stage.?);
                    try backend.eventBreak(.{ .stop = .{
                        .step = reached_step,
                        .shader = running.impl,
                    } });
                }
            };
    }

    fn setUniforms(stage: *frontend.Shader.Stage, desired_step: u32, desired_bp: u32) void {
        const program = stage.program.?;
        const step_selector_ref = gl.GetUniformLocation(program.ref.cast(gl.uint), instruments.Step.desiredStep(stage.stage));
        if (step_selector_ref >= 0) {
            gl.Uniform1ui(step_selector_ref, desired_step);
            log.debug("Setting {} desired step to {d}", .{ stage.ref, desired_step });
        } else {
            log.warn("Could not find {} step selector uniform in program {}", .{ stage.ref, program.ref });
        }

        const bp_selector = gl.GetUniformLocation(program.ref.cast(gl.uint), instruments.Step.desiredBP(stage.stage));
        if (bp_selector >= 0) {
            gl.Uniform1ui(bp_selector, desired_bp);
            log.debug("Setting {} desired breakpoint to {d}", .{ stage.ref, desired_bp });
        } else log.warn("Could not find {} bp selector uniform in program {}", .{ stage.ref, program.ref });
    }
};

pub const Variables = struct {};

pub const StackTrace = struct {
    pub fn onResult(
        _: *frontend,
        instrumentation: decls.Result,
        readbacks: *const std.AutoArrayHashMapUnmanaged(decls.ReadbackId, decls.Readback),
        _: *const decls.PlatformParamsGL,
    ) anyerror!void {
        const program = frontend.Shader.Program.fromOpaque(instrumentation.program);
        if (instruments.Step.responses(&program.state.?.channels)) |responses| {
            if (responses.reached) |reached| {
                const local_step = try responses.localStep(reached.id);
                const stage = local_step.part.stage;
                if (stage.state) |state| {
                    if (readbacks.get(instruments.StackTrace.id)) |readback| {
                        if (instruments.StackTrace.traceResponse(&state.channels)) |trace| {
                            const trace_length = std.mem.bytesAsValue(u32, readback.data[0..4]);
                            log.debug("Stack trace length {d}", .{trace_length.*});
                            const trace_data = std.mem.bytesAsSlice(
                                debug.StackFrame.Id,
                                readback.data[4 .. 4 + (trace_length.* * @sizeOf(debug.StackFrame.Id))],
                            );
                            trace.* = trace_data;
                        }
                    }
                }
            }
        }
    }

    pub fn onBeforeDraw(_: *frontend, instrumentation: decls.Result) anyerror!void {
        const program = frontend.Shader.Program.fromOpaque(instrumentation.program);
        if (program.state.?.uniforms_dirty) {
            // Update uniforms
            var stages = program.stages.iterator();
            while (stages.next()) |entry| {
                const shader_ref = entry.key_ptr.*;
                const stage = entry.value_ptr.*;

                const thread_select_ref = gl.GetUniformLocation(stage.program.?.ref.cast(gl.uint), instruments.PivotThread.selector(stage.stage).ptr);
                if (thread_select_ref >= 0) {
                    const resp = instruments.Step.responses(&program.state.?.channels) orelse continue;
                    if (stage.selected and (if (try resp.stoppedStage()) |s| s == stage else true)) {
                        const selected_thread = try stage.pvotThreadLinear();
                        gl.Uniform1ui(thread_select_ref, @intCast(selected_thread + 1));
                        log.debug("Setting {} selected thread to {d}", .{ stage.ref, selected_thread });
                    } else {
                        gl.Uniform1ui(thread_select_ref, 0);
                        log.debug("{} is deselected or not stopped", .{stage.ref});
                    }
                } else {
                    log.warn("Could not find thread selector uniform in stage {x}", .{shader_ref});
                }
            }
        }
    }
};
