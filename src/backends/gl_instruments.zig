// Copyright (C) 2025  Ondřej Sabela
//
// SPDX-License-Identifier: LicenseRef-MITNC-1.1
// Rights-Reserved: TDM reserved under EU 2019/790 Art. 4(3), subject to LICENSE
//
// This file is part of Deshader and is licensed under the
// MIT + No Capture License (MITNC-1.1). See LICENSE.md for details.

//! Instrument Clients implementation for OpenGL backend

// zlinter-disable require_doc_comment - This file is WIP and the rules are relaxed for now
const std = @import("std");

const log = @import("common").log;
const gl = @import("gl");
const decls = @import("../declarations/instrumentation.zig");
const debug = @import("../services/debug.zig");
const Frontend = @import("../services/frontend.zig");
const instruments = @import("../services/instruments.zig");
const backend = @import("gl.zig");

/// Processes the output from the `Step` instrument - the stepping and breakpoints logic.
pub const step = struct {
    const id = instruments.step.id;

    pub fn onBeforeDraw(_: *Frontend, instrumentation: decls.Result) anyerror!void {
        // Update uniforms
        const program = Frontend.Shader.Program.fromOpaque(instrumentation.program);
        const p_state = &(program.state orelse return error.NoInstrumentation);
        if (p_state.uniforms_dirty) for (program.stages.values()) |stage| {
            if (!stage.selected) continue;
            const state = stage.state orelse continue;
            if (instruments.step.controls(&state.channels)) |controls| {
                if (controls.desired_step) |desired_step| {
                    setUniforms(stage, .{ .desired_step = desired_step, .desired_bp = controls.desired_bp });
                }
            }
        };
        if (instruments.step.responses(&p_state.channels)) |responses| {
            responses.reached = null;
        }
    }

    pub fn onRestore(_: *Frontend, program: *decls.Program) anyerror!void {
        const p = Frontend.Shader.Program.fromOpaque(program);
        for (p.stages.values()) |stage|
            if (stage.selected)
                if (stage.state) |state| if (instruments.step.controls(&state.channels)) |controls| if (controls.desired_step) |_|
                    if (instruments.step.responses(&p.state.?.channels)) |responses| if (responses.reached) |_| {
                        setUniforms(stage, .{ .desired_step = std.math.maxInt(u32), .desired_bp = std.math.maxInt(u32) });
                    };
    }

    pub fn onResult(
        service: *Frontend,
        instrumentation: decls.Result,
        readbacks: *const std.array_hash_map.Auto(decls.ReadbackId, decls.Readback),
        _: *const decls.PlatformParamsGL,
    ) anyerror!void {
        const program = Frontend.Shader.Program.fromOpaque(instrumentation.program);
        const p_state = &program.state.?;

        // Debug adapter Breakpoint IDs
        var bp_hit_ids = std.array_hash_map.Auto(usize, void){};
        defer bp_hit_ids.deinit(service.allocator);

        var reached_local: ?usize = null;
        var reached_stage: ?Frontend.Shader.Stage.Ref = null;

        // Retrieve the hit storage
        if (readbacks.get(instruments.step.id)) |readback|
            if (instruments.step.responses(&p_state.channels)) |responses| {
                //responses.reached = null;
                const threads_hits = std.mem.bytesAsSlice(
                    instruments.step.Responses.ReachedStep,
                    readback.data,
                );
                // Scan for hits
                var min_id: instruments.step.T = std.math.maxInt(instruments.step.T);
                var min_counter: instruments.step.T = std.math.maxInt(instruments.step.T);
                var min_thread: usize = std.math.maxInt(u32);
                var min_stage: ?*Frontend.Shader.Stage = null;
                for (0.., threads_hits) |thread, hit| {
                    if (hit.id > 0) { // 1-based (0 means no hit)
                        const step_counter_i = hit.counter;
                        // The index within the global step number space
                        const step_global_i = hit.id - 1;
                        // find the corresponding local step for SourcePart
                        const offset = try responses.localStepOffset(step_global_i);
                        const local = step_global_i - offset.offset;

                        if (offset.part.step_breakpoints.get(local)) |global_bp_id| {
                            _ = try bp_hit_ids.getOrPut(service.allocator, global_bp_id);
                        }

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
                    const running = try Frontend.Running.Locator.from(service, reached_stage orelse {
                        log.err("No stage reached", .{});
                        return;
                    });
                    try backend.eventBreak(.{
                        .stopOnBreakpoint = .{
                            .shader = running.impl, // TODO send hit ids with some smart way to free them after sending
                        },
                    });
                } else if (reached_local) |reached_step| { // There was no breakpoint at this step, so the event is "stepping"
                    const running = try Frontend.Running.Locator.from(service, reached_stage.?);
                    try backend.eventBreak(.{ .stop = .{
                        .step = reached_step,
                        .shader = running.impl,
                    } });
                }
            };
    }

    fn setUniforms(stage: *Frontend.Shader.Stage, options: struct { desired_step: u32, desired_bp: u32 }) void {
        const desired_step = options.desired_step;
        const desired_bp = options.desired_bp;
        const program = stage.program.?;
        const step_selector_ref = gl.GetUniformLocation(program.ref.cast(gl.uint), instruments.step.desiredStep(stage.stage));
        if (step_selector_ref >= 0) {
            gl.Uniform1ui(step_selector_ref, desired_step);
            log.debug("Setting {} desired step to {d}", .{ stage.ref, desired_step });
        } else {
            log.warn("Could not find {} step selector uniform in program {}", .{ stage.ref, program.ref });
        }

        const bp_selector = gl.GetUniformLocation(program.ref.cast(gl.uint), instruments.step.desiredBP(stage.stage));
        if (bp_selector >= 0) {
            gl.Uniform1ui(bp_selector, desired_bp);
            log.debug("Setting {} desired breakpoint to {d}", .{ stage.ref, desired_bp });
        } else log.warn("Could not find {} bp selector uniform in program {}", .{ stage.ref, program.ref });
    }
};

pub const variables = struct {};

pub const stack_trace = struct {
    pub fn onResult(
        _: *Frontend,
        instrumentation: decls.Result,
        readbacks: *const std.array_hash_map.Auto(decls.ReadbackId, decls.Readback),
        _: *const decls.PlatformParamsGL,
    ) anyerror!void {
        const program = Frontend.Shader.Program.fromOpaque(instrumentation.program);
        if (instruments.step.responses(&program.state.?.channels)) |responses| {
            if (responses.reached) |reached| {
                const local_step = try responses.localStep(reached.id);
                const stage = local_step.part.stage;
                if (stage.state) |state| {
                    if (readbacks.get(instruments.stack_trace.id)) |readback| {
                        if (instruments.stack_trace.traceResponse(&state.channels)) |trace| {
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

    pub fn onBeforeDraw(_: *Frontend, instrumentation: decls.Result) anyerror!void {
        const program = Frontend.Shader.Program.fromOpaque(instrumentation.program);
        if (program.state.?.uniforms_dirty) {
            // Update uniforms
            var stages = program.stages.iterator();
            while (stages.next()) |entry| {
                const shader_ref = entry.key_ptr.*;
                const stage = entry.value_ptr.*;

                const thread_select_ref = gl.GetUniformLocation(
                    stage.program.?.ref.cast(gl.uint),
                    instruments.pivot_thread.selector(stage.stage).ptr,
                );
                if (thread_select_ref >= 0) {
                    const resp = instruments.step.responses(&program.state.?.channels) orelse continue;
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
