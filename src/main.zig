// Copyright (C) 2025  Ondřej Sabela
//
// SPDX-License-Identifier: LicenseRef-MITNC-1.1
// Rights-Reserved: TDM reserved under EU 2019/790 Art. 4(3), subject to LICENSE
//
// This file is part of Deshader and is licensed under the
// MIT + No Capture License (MITNC-1.1). See LICENSE.md for details.

//! Contains:
//! Code that will be executed upon library load
//! Public API for interaction with Deshader library (shader tagging etc.)

const std = @import("std");
const builtin = @import("builtin");
const common = @import("common");
const build_options = @import("options");
const log = common.log;
const backends = @import("backends.zig");
const Commands = @import("commands.zig");
const declarations = @import("declarations.zig");
const debug = @import("services/debug.zig");
const Frontend = @import("services/frontend.zig");

const loaders = @import("backends/loaders.zig");
const transitive = @import("backends/transitive.zig");

const String = []const u8;

/// Defines logging options for the whole library
pub const std_options = common.logging.std_options;

//
// Public API
//

//#region Public API
const err_format = "{s}: {any}";

// Simplify declarations to allow generating stubs from this `main.zig` file without importing other files
const BreakpointResult = declarations.shaders.BreakpointResult;
const StagePayload = declarations.shaders.StagePayload;
const ProgramPayload = declarations.shaders.ProgramPayload;
const ExistsBehavior = declarations.shaders.ExistsBehavior;
const Service = declarations.types.Service;

// zlinter-disable max_positional_args
// zlinter-disable require_doc_comment
pub export fn deshaderAcquireServiceGL() callconv(.c) ?*Service {
    return backends.gl.current.toOpaque(); // TODO locking
}

pub export fn deshaderAddSourceBreakpoint(
    service: *Service,
    ref: u64,
    part: usize,
    line: usize,
    column: usize,
    condition: ?[*:0]const u8,
    hit_condition: ?[*:0]const u8,
    log_message: ?[*:0]const u8,
) callconv(.c) BreakpointResult {
    if (wrapErrorHandling(addSourceBreakpoint, .{ service, AddSourceBreakpointOptions{
        .ref = ref,
        .part = part,
        .line = line,
        .column = column,
        .condition = condition,
        .hit_condition = hit_condition,
        .log_message = log_message,
    } })) |result| {
        return result;
    } else {
        return .{
            .verified = false,
            .reason = "failed",
        };
    }
}

const AddSourceBreakpointOptions = struct {
    ref: u64,
    part: usize,
    line: usize,
    column: usize,
    condition: ?[*:0]const u8,
    hit_condition: ?[*:0]const u8,
    log_message: ?[*:0]const u8,
};

fn addSourceBreakpoint(
    service: *Service,
    options: AddSourceBreakpointOptions,
) !BreakpointResult {
    const ref = options.ref;
    const part = options.part;
    const line = options.line;
    const column = options.column;
    const condition = options.condition;
    const hit_condition = options.hit_condition;
    const log_message = options.log_message;
    const result = try Frontend.fromOpaque(service).addBreakpoint(
        Frontend.ResourceLocator.fromSourceRef(@fromBackingInt(@intCast(ref)), part),
        debug.SourceBreakpoint{
            .line = line,
            .column = if (column != 0) column else null,
            .condition = if (condition) |c| std.mem.span(c) else null,
            .hitCondition = if (hit_condition) |c| std.mem.span(c) else null,
            .logMessage = if (log_message) |c| std.mem.span(c) else null,
        },
    );

    defer if (result.message) |m| common.allocator.free(m);
    defer if (result.reason) |r| common.allocator.free(r);

    return .{
        .id = result.id,
        .verified = result.verified,
        .message = if (result.message) |m| try common.allocator.dupeSentinel(u8, m, 0) else null,
        .line = result.line orelse 0,
        .column = result.column orelse 0,
        .end_line = result.endLine orelse 0,
        .end_column = result.endColumn orelse 0,
        .reason = if (result.reason) |r| try common.allocator.dupeSentinel(u8, r, 0) else null,
    };
}

pub export fn deshaderClearSourceBreakpoints(service: *Service, ref: u64, part: usize) callconv(.c) void {
    Frontend.fromOpaque(service).clearBreakpoints(Frontend.ResourceLocator.fromSourceRef(@fromBackingInt(@intCast(ref)), part)) catch |err| {
        log.err(err_format, .{ @src().fn_name, err });
        if (@errorReturnTrace()) |trace| {
            std.debug.dumpErrorReturnTrace(trace);
        }
    };
}

pub export fn deshaderClearStageBreakpoints(service: *Service, ref: u64) callconv(.c) void {
    Frontend.fromOpaque(service).clearStageBreakpoints(Frontend.ResourceLocator.fromSourceRef(@fromBackingInt(@intCast(ref)), 0)) catch |err| {
        log.err(err_format, .{ @src().fn_name, err });
        if (@errorReturnTrace()) |trace| {
            std.debug.dumpErrorReturnTrace(trace);
        }
    };
}

pub export fn deshaderFreeList(list: [*]const [*:0]const u8, count: usize) callconv(.c) void {
    for (list[0..count]) |item| {
        common.allocator.free(std.mem.span(item));
    }
    common.allocator.free(list[0..count]);
}

pub export fn deshaderListPrograms(
    path: [*:0]const u8,
    recursive: bool,
    count: *usize,
    physical: bool,
    meta: bool,
    postfix: ?[*:0]const u8,
) callconv(.c) ?[*]const [*:0]const u8 {
    var result = backends.gl.current.Programs.listDir(
        common.allocator,
        std.mem.span(path),
        .{
            .recursive = recursive,
            .physical = physical,
            .meta = meta,
            .nested_postfix = if (postfix) |n| std.mem.span(n) else null,
        },
    ) catch return null;
    count.* = result.items.len;
    return (result.toOwnedSlice(common.allocator) catch return null).ptr;
}

pub export fn deshaderListSources(
    path: [*:0]const u8,
    recursive: bool,
    count: *usize,
    physical: bool,
    meta: bool,
    postfix: ?[*:0]const u8,
) callconv(.c) ?[*]const [*:0]const u8 {
    var result = backends.gl.current.Shaders.listDir(
        common.allocator,
        std.mem.span(path),
        .{
            .recursive = recursive,
            .physical = physical,
            .meta = meta,
            .nested_postfix = if (postfix) |n| std.mem.span(n) else null,
        },
    ) catch return null;
    count.* = result.items.len;
    return (result.toOwnedSlice(common.allocator) catch return null).ptr;
}

/// If `program` == 0, then list all programs. Else list shader stages of a particular program
pub export fn deshaderListProgramsUntagged(
    count: *usize,
    ref_or_root: usize,
    meta: bool,
    nested_postfix: ?[*:0]const u8,
) callconv(.c) ?[*]const [*:0]const u8 {
    const result = backends.gl.current.Programs.listUntagged(
        common.allocator,
        @fromBackingInt(@intCast(ref_or_root)),
        meta,
        if (nested_postfix) |n| std.mem.span(n) else null,
        null,
    ) catch return null;
    count.* = result.len;
    return @ptrCast(result);
}

pub export fn deshaderListSourcesUntagged(
    count: *usize,
    ref_or_root: usize,
    meta: bool,
    nested_postfix: ?[*:0]const u8,
) callconv(.c) ?[*]const [*:0]const u8 {
    const result = backends.gl.current.Shaders.listUntagged(
        common.allocator,
        @fromBackingInt(@intCast(ref_or_root)),
        meta,
        if (nested_postfix) |n| std.mem.span(n) else null,
        null,
    ) catch return null;
    count.* = result.len;
    return @ptrCast(result);
}

pub export fn deshaderRemoveBreakpoint(service: *Service, ref: u64, part: usize, id: usize) callconv(.c) void {
    Frontend.fromOpaque(service).removeBreakpoint(Frontend.ResourceLocator.fromSourceRef(@fromBackingInt(@intCast(ref)), part), id) catch |err| {
        log.err(err_format, .{ @src().fn_name, err });
        if (@errorReturnTrace()) |trace| {
            std.debug.dumpErrorReturnTrace(trace);
        }
    };
}

/// Does not delete the contents itself, just the tag
pub export fn deshaderUntag(path: [*:0]const u8, dir: bool) callconv(.c) usize {
    backends.gl.current.Shaders.untag(std.mem.span(path), dir) catch |err| {
        log.err(err_format, .{ @src().fn_name, err });
        if (@errorReturnTrace()) |trace| {
            std.debug.dumpErrorReturnTrace(trace);
        }
        return @intFromError(err);
    };
    return 0;
}

pub export fn deshaderRemoveStage(ref: u64) callconv(.c) usize {
    backends.gl.current.Shaders.remove(@fromBackingInt(@intCast(ref))) catch |err| {
        log.err(err_format, .{ @src().fn_name, err });
        if (@errorReturnTrace()) |trace| {
            std.debug.dumpErrorReturnTrace(trace);
        }
        return @intFromError(err);
    };
    return 0;
}

pub export fn deshaderReturnServiceGL() callconv(.c) void {
    // TODO locking
}

/// # Shader tagging
/// Deshader creates a virtual file system for better management of your shaders. Use these functions to assign filesystem locations to your shaders
/// and specify dependencies between them. Call them just before you call `glShaderSource` or similar functions.
/// `path` cannot contain '>'
///
/// Alternatively, glNamedStringARB or glObjectLabel can be used to tag shaders.
pub export fn deshaderTag(ref: u64, part_index: usize, path: [*:0]const u8, if_exists: ExistsBehavior) callconv(.c) usize {
    _ = backends.gl.current.Shaders.assignTag(@fromBackingInt(@intCast(ref)), part_index, std.mem.span(path), if_exists) catch |err| {
        log.err(err_format, .{ @src().fn_name, err });
        if (@errorReturnTrace()) |trace| {
            std.debug.dumpErrorReturnTrace(trace);
        }
        return @intFromError(err);
    };
    return 0;
}

/// Set a physical folder as a workspace for shader sources
pub export fn deshaderPhysicalWorkspace(virt: [*:0]const u8, physical: [*:0]const u8) callconv(.c) usize {
    _ = _try: {
        backends.gl.current.mapPhysicalToVirtual(std.mem.span(physical), Frontend.ResourceLocator.parse(std.mem.span(virt)) catch |err|
            break :_try err) catch |err| break :_try err;
    } catch |err| {
        log.err(err_format, .{ @src().fn_name, err });
        if (@errorReturnTrace()) |trace| {
            std.debug.dumpErrorReturnTrace(trace);
        }
        return @intFromError(err);
    };
    return 0;
}

pub export fn deshaderTaggedProgram(payload: ProgramPayload, behavior: ExistsBehavior) callconv(.c) usize {
    backends.gl.current.programCreateUntagged(payload) catch |err| {
        log.err(err_format, .{ @src().fn_name, err });
        if (@errorReturnTrace()) |trace| {
            std.debug.dumpErrorReturnTrace(trace);
        }
        return @intFromError(err);
    };
    _ = backends.gl.current.Programs.assignTag(@fromBackingInt(@intCast(payload.ref)), 0, std.mem.span(payload.path.?), behavior) catch |err| {
        log.err(err_format, .{ @src().fn_name, err });
        if (@errorReturnTrace()) |trace| {
            std.debug.dumpErrorReturnTrace(trace);
        }
        return @intFromError(err);
    };
    return 0;
}

pub export fn deshaderTaggedSources(payload: StagePayload, if_exists: ExistsBehavior) callconv(.c) usize {
    std.debug.assert(payload.count == 1);
    std.debug.assert(payload.paths != null);
    backends.gl.current.stageCreateUntagged(payload) catch |err| {
        log.err(err_format, .{ @src().fn_name, err });
        if (@errorReturnTrace()) |trace| {
            std.debug.dumpErrorReturnTrace(trace);
        }
        return @intFromError(err);
    };
    for (0..payload.count) |i| {
        if (payload.paths.?[i]) |path| {
            _ = backends.gl.current.Programs.assignTag(@fromBackingInt(@intCast(payload.ref)), i, std.mem.span(path), if_exists) catch |err| {
                log.err(err_format, .{ @src().fn_name, err });
                if (@errorReturnTrace()) |trace| {
                    std.debug.dumpErrorReturnTrace(trace);
                }
                return @intFromError(err);
            };
        }
    }
    return 0;
}

/// Set multithreaded debugging mode.
/// - In `single` mode, only the selected shader thread will report debugging data.
/// - In `all` mode, all shader threads will report debugging data simultaneously and the selected pivot thread is only a flag for which thread should
///   be tracked in the UI.
pub export fn deshaderThreadMode(single: bool) callconv(.c) void {
    if (single != Frontend.single_thread_mode) {
        Frontend.single_thread_mode = single;
        for (Frontend.allServices()) |s| {
            s.invalidate();
        }
    }
}

/// Writes a pointer to deshader version string to `output`. The string is null-terminated.
pub export fn deshaderVersion(output: ?*[*:0]const u8) callconv(.c) void {
    if (output) |o| {
        o.* = build_options.version.ptr;
    } else {
        log.info("Deshader version: {s}", .{build_options.version});
    }
}
// zlinter-enable require_doc_comment

//#endregion

//
// Startup logic
//

//#region Startup logic
// zlinter-disable-next-line function_naming require_doc_comment - DllMain is a Windows API function
pub fn DllMain(
    instance: std.os.windows.HINSTANCE,
    reason: std.os.windows.DWORD,
    reserved: std.os.windows.LPVOID,
) callconv(std.lang.CallingConvention.winapi) std.os.windows.BOOL {
    _ = instance;
    _ = reserved;

    if (builtin.target.os.tag == .windows) {
        const dll_process_detach = 0;
        const dll_process_attach = 1;
        switch (reason) {
            dll_process_attach => wrapErrorRunOnLoad(),
            dll_process_detach => finalize(),
            else => {},
        }
    }
    return std.os.windows.BOOL.TRUE;
}
comptime {
    if (build_options.otype != .none) {
        switch (builtin.os.tag) {
            .windows => @export(&DllMain, .{
                .name = "DllMain",
            }),
            .macos => {
                const i = &wrapErrorRunOnLoad;
                const f = &finalize;
                @export(i, .{ .name = "__init", .section = "__DATA,__mod_init_func" });
                @export(f, .{ .name = "__term", .section = "__DATA,__mod_term_func" });
            },
            else => {
                const i = &wrapErrorRunOnLoad;
                const f = &finalize;
                @export(&i, .{ .name = "init_array", .section = ".init_array" });
                @export(&f, .{ .name = "fini_array", .section = ".fini_array" });
            },
        }
    }
}

/// Will be called on Deshader shared library load
fn runOnLoad() !void {
    if (!common.initialized) { // races with the intercepted dlopen but should be on the same thread
        try common.init(); // init allocator and env
    }

    try loaders.loadGlLib(); // at least load gl lib to forward calls. This must be done to ensure any host program has usable GL
    try transitive.transitive_symbols.loadOriginal();

    if (!loaders.ignored) {
        // maybe it was not checked yet
        loaders.checkIgnoredProcess();
    }

    if (loaders.ignored) {
        log.info("This process is ignored", .{});
        return;
    }
    if (common.env.get(common.env_prefix ++ "HOOKED") == null) {
        common.env.set(common.env_prefix ++ "HOOKED", "1");
    } else {
        return;
    }
    try Frontend.initStatic(common.allocator);

    var configs = std.ArrayList(Commands.MutliListener.Config).empty;
    defer configs.deinit(common.allocator);
    const default = try parseConfigAlloc(common.env.get(common.env_prefix ++ "COMMANDS") orelse
        common.default_ws_url, common.default_ws_url, common.default_ws_port_n);
    try configs.append(common.allocator, default);
    if (common.env.get(common.env_prefix ++ "COMMANDS_WS")) |w| {
        const c = try parseConfigAlloc(w, common.default_ws_url, common.default_ws_port_n);
        if (configNotEqual(c, configs.getLastOrNull())) {
            try configs.append(common.allocator, c);
        } else {
            common.allocator.free(c.host);
        }
    }
    if (common.env.get(common.env_prefix ++ "COMMANDS_HTTP")) |h| {
        const c = try parseConfigAlloc(h, common.default_http_url, common.default_http_port_n);
        if (configNotEqual(c, default)) {
            try configs.append(common.allocator, c);
        } else {
            common.allocator.free(c.host);
        }
    }

    Commands.instance = try Commands.MutliListener.start(common.allocator, configs.items);
    for (configs.items) |c| common.allocator.free(c.host);
}

/// Will be called upon Deshader library unload
fn finalize() callconv(.c) void {
    // Inlining is disabled because Zig would otherwise optimize out all the conditions in release mode (compiler bug?)
    const exe = @call(.never_inline, common.selfExePath, .{}) catch "?";
    @call(.never_inline, log.debug, .{ "Unloading Deshader library from {s}", .{exe} });
    defer @call(.never_inline, common.deinit, .{});

    @call(.never_inline, loaders.deinit, .{}); // also deinits gl_shaders
    if (Commands.instance) |i| {
        @call(.never_inline, Commands.MutliListener.stop, .{i});
        @call(.never_inline, std.mem.Allocator.destroy, .{ common.allocator, i });
    }
    if (!loaders.ignored) {
        @call(.never_inline, Frontend.deinitStatic, .{});
    }
}

/// Will be called upon Deshader library load and BEFORE the host application's main()
fn wrapErrorRunOnLoad() callconv(.c) void {
    runOnLoad() catch |err| {
        log.err("Initialization error: {any}", .{err});
        if (@errorReturnTrace()) |trace| {
            std.debug.dumpErrorReturnTrace(trace);
        }
    };
}

//#endregion

fn parseConfigAlloc(uri: ?String, default: String, default_port: u16) !Commands.MutliListener.Config {
    const parsed = if (uri) |u|
        std.Uri.parse(u) catch std.Uri.parseAfterScheme(std.mem.sliceTo(default, ':'), u) catch fallback: {
            log.err("Invalid URI: {s}", .{u});
            // zlinter-disable-next-line no_swallow_error - default hardcoded URL should always be parseable
            break :fallback std.Uri.parse(default) catch unreachable;
        }
    else
        std.Uri.parse(default) catch unreachable;
    return .{
        .host = try common.allocator.print("{}", .{
            // zlinter-disable-next-line no_swallow_error - default hardcoded URL should always be parseable
            std.fmt.alt(parsed.host orelse (std.Uri.parse(default) catch unreachable).host.?, .formatRaw),
        }),
        .port = parsed.port orelse default_port,
        .protocol = if (std.ascii.eqlIgnoreCase(parsed.scheme, "ws")) .websocket else .http,
    };
}

fn configNotEqual(a: Commands.MutliListener.Config, mb: ?Commands.MutliListener.Config) bool {
    if (mb) |b| if (a.protocol != b.protocol or !std.ascii.eqlIgnoreCase(a.host, b.host) or a.port != b.port) {
        return true;
    };
    return false;
}

/// Convenience function for wrapping function calls, catching errors and logging them
fn wrapErrorHandling(comptime function: anytype, _args: anytype) ?@typeInfo(@typeInfo(@TypeOf(function)).@"fn".return_type.?).error_union.payload {
    return @call(.auto, function, _args) catch |err| {
        log.err("Error in {s}({}): {} {?}", .{ @typeName(@TypeOf(function)), _args, err, @errorReturnTrace() });
        return null;
    };
}
