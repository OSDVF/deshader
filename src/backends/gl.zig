// Copyright (C) 2025  Ondřej Sabela
//
// SPDX-License-Identifier: LicenseRef-MITNC-1.1
// Rights-Reserved: TDM reserved under EU 2019/790 Art. 4(3), subject to LICENSE
//
// This file is part of Deshader and is licensed under the
// MIT + No Capture License (MITNC-1.1). See LICENSE.md for details.

//! ## Instrumentation Runtime Backend for OpenGL
//!
//! See `instrumentation` for details about the whole instrumentation architecture design.
//!  Rendering and shader instrumentation frontend service implementation for OpenGL.
//! Contains functions prefixed with `gl` which are interceptor functions for OpenGL API calls.

// TODO: support MESA debug extensions? (MESA_program_debug, MESA_shader_debug)
// TODO: support GL_ARB_shading_language_include (nvidia's), GL_GOOGLE_include_directive and GL_GOOGLE_cpp_style_line_directive
// TODO: error checking
// TODO: support older OpenGL, GLES
// https://github.com/msqrt/shader-printf
// TODO: deleting objects
const std = @import("std");
const builtin = @import("builtin");
const gl = @import("gl");
const build_options = @import("options");
const decls = @import("../declarations.zig");
const frontend = @import("../services/frontend.zig");
const Processor = @import("../services/processor.zig");
const gl_instruments = @import("gl_instruments.zig");
const common = @import("common");
const log = common.log;
const commands = @import("../commands.zig");
const main = @import("../main.zig");
const loaders = @import("loaders.zig");
const debug = @import("../services/debug.zig");
const ids = @import("c_commands");

const CString = [*:0]const u8;
const String = []const u8;
const Support = Processor.Config.Capabilities;

const BufferType = enum(gl.@"enum") {
    AtomicCounter = gl.ATOMIC_COUNTER_BUFFER,
    ShaderStorage = gl.SHADER_STORAGE_BUFFER,
    TransformFeedback = gl.TRANSFORM_FEEDBACK_BUFFER,
    Uniform = gl.UNIFORM_BUFFER,
};

/// Managed per-context state & Instrumentation Backend state. Initialized in `makeCurrent`.
/// Stores descriptive information that cannot be directly queried from OpenGL.
const ContextState = struct {
    /// Suspend the drawing thread after the next event processing cycle.
    suspend_drawing: bool = false,
    /// Events that will be sent to the Command System.
    events: common.EventDispatcher(commands.Event, true),

    gl: loaders.GlBackend, // TODO: encapsulate the whole gl.zig into a backend-specific service
    queries: extern struct {
        primitives: gl.uint = 0, // GL_PRIMITIVES_GENERATED​​
        samples: gl.uint = 0, // GL_SAMPLES_PASSED​
        time: gl.uint = 0, // GL_TIME_ELAPSED​
    } = .{},
    queries_xfb: std.ArrayListUnmanaged(gl.uint) = .empty, // GL_TRANSFORM_FEEDBACK_PRIMITIVES_WRITTEN​

    // memory for used indexed buffer binding indexed. OpenGL does not provide a standard way to query them.
    indexed_buffer_bindings: std.EnumMap(BufferType, usize) = .{},
    /// Platform limits
    max: struct {
        attachments: gl.uint = 0,
        buffers: gl.int = 0,
        /// Transform feedback platform limits
        xfb: struct {
            streams: gl.int = 0,
            buffers: gl.int = 0,
            sep_components: gl.int = 0,
            sep_attribs: gl.int = 0,
            interleaved_components: gl.int = 0,
        } = .{},
    } = .{},
    // SAFETY: assigned after the context is created
    proc_table: gl.ProcTable = undefined,

    replacement_attachment_textures: [32]gl.uint = @splat(0),
    /// Readback buffers for supplying contents defined by `OutputStorage`s to `InstrumentClient`s
    readbacks: std.AutoArrayHashMapUnmanaged(decls.instrumentation.ReadbackId, decls.instrumentation.Readback) = .empty,
    /// Maps the backing readback storages to the IDs of their descriptors (`instrumentation.Readback`) - used for reusing readbacks across
    /// re-instrumentation.
    readbacks_cache: std.AutoArrayHashMapUnmanaged(decls.types.PlatformRef, decls.instrumentation.ReadbackId) = .empty,
    search_paths: std.AutoHashMapUnmanaged(frontend.Shader.Stage.Ref, []String) = .empty,
    /// Maps buffer textures to the underlying buffer refs
    tex_buffers: std.AutoHashMapUnmanaged(gl.uint, gl.uint) = .empty,
    tex_target: std.AutoHashMapUnmanaged(gl.uint, gl.@"enum") = .empty,

    /// Queues the event to be sent to the Command System.
    pub fn addEvent(self: *@This(), event: commands.Event) !void {
        const arena = std.heap.ArenaAllocator.init(common.allocator);
        try self.events.dispatchAsync(event, arena);
    }

    /// Queues the event to be sent to the Command System and schedules the drawing thread to be suspended after the next event processing cycle.
    /// The drawing thread will be resumed when `commands.unPause` is called.
    pub fn eventBreak(self: *@This(), event: commands.Event) !void {
        try self.addEvent(event);
        self.suspend_drawing = true;
    }

    fn getCachedReadback(self: *@This(), key: decls.types.PlatformRef) ?*decls.instrumentation.Readback {
        return self.readbacks.getPtr(self.readbacks_cache.get(key).?);
    }

    /// Fill with data from buffer or interface into Readback
    fn hydrateReadback(
        self: *@This(),
        key: decls.instrumentation.ReadbackId,
        storage: *Processor.OutputStorage,
        stage: *const frontend.Shader.Stage,
    ) !void {
        if (!storage.lazy) {
            const program_st = stage.program.?.state.?;
            const readback: *decls.instrumentation.Readback = self.readbacks.getPtr(key).?;
            switch (storage.location) {
                .interface => |interface| {
                    switch (stage.stage) {
                        .gl_fragment, .vk_fragment => {
                            // read pixels to the main memory synchronously
                            gl.ReadBuffer(@as(gl.@"enum", @intCast(interface.location)) + gl.COLOR_ATTACHMENT0);
                            const format = formatToPlatform(interface.format);

                            try readPixels(.{
                                .x = @intCast(interface.x),
                                .y = @intCast(interface.y),
                                .width = @intCast(program_st.params.context.screen[0]),
                                .height = @intCast(program_st.params.context.screen[1]),
                                .format = format.format,
                                .type = format.type, // The same format as the texture
                                .buf_size = @intCast(readback.data.len),
                                .pixels = readback.data.ptr,
                            });
                        },
                        else => unreachable, // TODO transform feedback
                    }
                },
                .buffer => |buffer| {
                    gl.BindBuffer(gl.COPY_READ_BUFFER, @intCast(readback.ref)); // to not destroy Storage Buffer bindings
                    // TODO: use mapBuffer
                    gl.GetBufferSubData(gl.COPY_READ_BUFFER, @intCast(buffer.offset), @intCast(readback.data.len), readback.data.ptr);
                    if (common.logging.std_options.log_level == .debug) {
                        log.debug(
                            "Readback {x} begins {x} {x} {x} {x}",
                            .{ key, readback.data[0], readback.data[1], readback.data[2], readback.data[3] },
                        );
                    }
                },
            }
        }
    }

    fn deinit(s: *@This()) void {
        s.events.deinit();

        var sit = s.search_paths.valueIterator();
        while (sit.next()) |val| {
            for (val.*) |v| {
                common.allocator.free(v);
            }
            common.allocator.free(val.*);
        }
        s.search_paths.deinit(common.allocator);

        const prev_proc_table = gl.getCurrentProcTable();
        gl.makeProcTableCurrent(&s.proc_table);
        gl.DeleteQueries(@intCast(s.queries_xfb.items.len), s.queries_xfb.items.ptr);
        s.queries_xfb.deinit(common.allocator);

        for (s.replacement_attachment_textures) |t| {
            if (t != 0) {
                gl.DeleteTextures(1, @ptrCast(@constCast(&t)));
            }
        }
        {
            for (s.readbacks.values()) |*v| {
                deinitReadback(v);
            }
        }
        s.readbacks.deinit(common.allocator);
        s.readbacks_cache.deinit(common.allocator);
        s.tex_buffers.deinit(common.allocator);
        s.tex_target.deinit(common.allocator);
        gl.makeProcTableCurrent(prev_proc_table);
    }

    fn deinitReadback(self: *decls.instrumentation.Readback) void {
        common.allocator.free(self.data);
        var r: gl.uint = @intCast(self.ref);
        if (gl.IsBuffer(r) == gl.TRUE) {
            gl.DeleteBuffers(1, (&r)[0..1]);
        } else {
            gl.DeleteTextures(1, (&r)[0..1]);
        }
    }

    /// For each event, all listeners will be notified and then the event will be send to the Command System.
    /// Then if `suspend_drawing` is true, the current thread will be suspended until `commands.unPause()` is called.
    fn processEvents(self: *@This()) void {
        while (if (self.events.queue.items.len > 1 or !self.suspend_drawing) self.events.processOne() else null) |event| {
            commands.instance.?.sendEvent(event) catch |err|
                log.err("Error sending event {}: {}", .{ event, err });
        }

        if (self.suspend_drawing) if (self.events.processOne()) |event| {
            commands.instance.?.eventBreak(event, waiterServe) catch |err|
                log.err("Error breaking on event {}: {}", .{ event, err });
        };
    }
};

const Request = enum { BorrowContext };
const Response = enum { ContextFree };

/// API-backend wide state of instrumentation for all contexts. Indexed by the GL context address.
var state: std.HashMapUnmanaged(*const frontend.BackendContext, ContextState, common.AddressContext(*const frontend.BackendContext), 80) = .empty;
var waiter = common.Waiter(Request, Response){};
/// The initial value is useful for comparing agains a different thread's service/context
const no_service: *frontend = @ptrCast(@alignCast(@constCast(&null)));
/// The global service instance which belongs to currently selected context.
// SAFETY: assigned after a context is selected.
pub threadlocal var current: *frontend = no_service;

// Functions to be wrapped by error handling
const actions = struct {
    const CreateNamedStringOptions = struct { namelen: gl.int, name: CString, stringlen: gl.int, string: CString };

    fn updateSearchPaths(shader: gl.uint, count: gl.sizei, paths: ?[*][*:0]const gl.char, lengths: ?[*]const gl.int) !void {
        const c_state = state.getPtr(current.context) orelse return;
        if (paths) |p| {
            const paths_d = try common.allocator.alloc(String, @intCast(count));
            for (p, paths_d, 0..) |path, *d, i| {
                d.* = try common.allocator.dupe(u8, path[0..realLength(if (lengths) |l| l[i] else -1, path)]);
            }

            try c_state.search_paths.put(common.allocator, @fromBackingInt(@intCast(shader)), paths_d);
        } else {
            // Free the paths
            if (c_state.search_paths.fetchRemove(@fromBackingInt(@intCast(shader)))) |kv| {
                for (kv.value) |v| {
                    common.allocator.free(v);
                }
                common.allocator.free(kv.value);
            }
        }
    }

    fn createNamedString(options: CreateNamedStringOptions) !void {
        const namelen = options.namelen;
        const name = options.name;
        const stringlen = options.stringlen;
        const string = options.string;
        const result = try current.Shaders.appendUntagged(.named_strings);
        if (result.new) {
            result.container.currentSourceHost = namedStringSourceAlloc;
            result.container.free = freeNamedString;
            result.container.language = decls.shaders.LanguageType.GLSL;
        }
        result.stored.source = string[0..realLength(stringlen, string)];
        _ = try current.Shaders.assignTag(.named_strings, result.index, name[0..realLength(namelen, name)], .Error);
    }
};

//
//#region Instrumentation
//

const Error = error{
    InvalidOperation,
    InvalidValue,
    InvalidEnum,
    InvalidFramebufferOperation,
    InvalidIndex,
    OutOfMemory,
    Unknown,
};

fn check() Error!void {
    const err = gl.GetError();
    if (err != gl.NO_ERROR) {
        return switch (err) {
            gl.INVALID_OPERATION => Error.InvalidOperation,
            gl.INVALID_INDEX => Error.InvalidIndex,
            gl.INVALID_FRAMEBUFFER_OPERATION => Error.InvalidFramebufferOperation,
            gl.INVALID_ENUM => Error.InvalidEnum,
            gl.INVALID_VALUE => Error.InvalidValue,
            else => Error.Unknown,
        };
    }
}

inline fn getInteger(parameter: gl.@"enum") Error!gl.int {
    // SAFETY: assigned right after
    var result: gl.int = undefined;
    gl.GetIntegerv(parameter, (&result)[0..1]);
    try check();
    return result;
}

inline fn getUinteger(parameter: gl.@"enum") Error!gl.uint {
    // SAFETY: assigned right after
    var result: gl.int = undefined;
    gl.GetIntegerv(parameter, (&result)[0..1]);
    try check();
    return @intCast(result);
}

/// Holds the state before the instrumentation process
const Snapshot = struct {
    copy_read: gl.uint = 0,
    copy_write: gl.uint = 0,
    /// The previous drawBuffers configuration
    draw_buffers: [32]gl.uint,
    draw_buffers_len: gl.uint,
    ab: gl.uint = 0,
    ebo: gl.uint = 0,
    pixel_pack_buffer: gl.uint,
    pack: Pack,
    unpack: Pack,
    /// The previous read framebuffer binding
    read_fbo: gl.uint = 0,
    read_buffer: gl.uint,
    /// The previous framebuffer binding
    fbo: gl.uint = 0,
    /// The previous renderbuffer binding
    rbo: gl.uint = 0,
    ssbo: gl.uint = 0,
    vao: gl.uint = 0,

    /// Writable memory snapshot
    memory: Memory,

    const Memory = struct {
        // TODO other types of writable
        textures: TextureCache,
        /// special source 0 means "buffer used by a texture"
        buffers: ObjectCache,
        renderbuffers: ObjectCache,

        pub fn capture(c_state: *ContextState, program: *const frontend.Shader.Program, draw_buffers: *const [32]gl.uint) !@This() {
            const program_ref = program.ref.cast(gl.uint);

            var buffers = ObjectCache.empty;
            var renderbuffers = ObjectCache.empty;
            var textures = TextureCache.empty;

            // query program interface
            { // Buffers
                var count: gl.int = 0;
                gl.GetProgramInterfaceiv(program_ref, gl.SHADER_STORAGE_BLOCK, gl.ACTIVE_RESOURCES, (&count)[0..1]);
                var i: gl.uint = 0;
                while (i < count) : (i += 1) {
                    const param: gl.@"enum" = gl.BUFFER_BINDING;
                    // SAFETY: assigned right after by OpenGL
                    var binding: gl.uint = undefined; // get the binding number
                    gl.GetProgramResourceiv(program_ref, gl.SHADER_STORAGE_BLOCK, i, 1, (&param)[0..1], 1, null, @ptrCast(&binding));
                    // SAFETY: assigned right after by OpenGL
                    var ref: gl.int = undefined;
                    gl.GetIntegeri_v(gl.SHADER_STORAGE_BUFFER_BINDING, binding, (&ref)[0..1]);

                    if (ref > 0) {
                        const ref_uint: gl.uint = @intCast(ref);
                        if (buffers.contains(ref_uint)) continue;
                        if (c_state.readbacks_cache.contains(ref_uint)) continue; // This is a Deshader internal readback buffer
                        copyBuffer(&buffers, ref_uint) catch continue;
                    }
                }
            }
            {
                // Images
                // SAFETY: assigned right after by OpenGL
                var count: gl.int = undefined;
                gl.GetProgramiv(program_ref, gl.ACTIVE_UNIFORMS, @ptrCast(&count));
                // SAFETY: assigned rght after by OpenGL
                var max_length: gl.int = undefined;
                gl.GetProgramiv(program_ref, gl.ACTIVE_UNIFORM_MAX_LENGTH, @ptrCast(&max_length));
                if (count > 0 and gl.GetError() == gl.NO_ERROR) {
                    var name = try common.allocator.allocSentinel(gl.char, @intCast(max_length - 1), 0);
                    defer {
                        name.len = @intCast(max_length - 1);
                        common.allocator.free(name);
                    }
                    for (0..@intCast(count)) |i| {
                        // SAFETY: assigned right after by OpenGL
                        var r: gl.@"enum" = undefined;
                        // SAFETY: assigned right after by OpenGL
                        var size: gl.int = undefined;
                        gl.GetActiveUniform(program_ref, @intCast(i), max_length, @ptrCast(&name.len), &size, &r, name.ptr);
                        if (gl.GetError() != gl.NO_ERROR) continue;
                        if (size != 1) continue; // image uniforms have size 1

                        // SAFETY: assigned right after by OpenGL
                        const location = gl.GetUniformLocation(program_ref, name.ptr);
                        if (location < 0) continue;

                        if (imageToTarget(@intCast(r))) |from_image| {
                            // SAFETY: assigned right after by OpenGL
                            var unit: gl.int = undefined;
                            gl.GetUniformiv(program_ref, location, (&unit)[0..1]);
                            if (unit > 0) {
                                // SAFETY: assigned right after by OpenGL
                                var texture: gl.int = undefined;
                                gl.GetIntegeri_v(gl.IMAGE_BINDING_NAME, @intCast(unit), @ptrCast(&texture));
                                // If texture > 0, this will also prove that the uniform is a image

                                if (texture > 0) {
                                    const target = c_state.tex_target.get(@intCast(texture)) orelse from_image;
                                    var level: gl.int = 0;
                                    gl.GetIntegeri_v(gl.IMAGE_BINDING_LEVEL, @intCast(unit), @ptrCast(&level));
                                    var is_layered: gl.int = 0;
                                    gl.GetIntegeri_v(gl.IMAGE_BINDING_LAYERED, @intCast(unit), @ptrCast(&is_layered));
                                    var layer: gl.int = 0;
                                    gl.GetIntegeri_v(gl.IMAGE_BINDING_LAYER, @intCast(unit), @ptrCast(&layer));

                                    copyTexture(
                                        &textures,
                                        &buffers,
                                        target,
                                        c_state,
                                        @intCast(texture),
                                        level,
                                        if (is_layered == gl.FALSE) layer else null,
                                    ) catch continue;
                                }
                            }
                        }
                    }
                }
            }
            {
                // Renderbuffers and framebuffer textures
                // enumerate renderbuffers used in drawbuffers, chgeck agains program interface
                var interface = try getOutputInterface(program_ref);
                defer interface.deinit(common.allocator);

                var last_interface_match: usize = 0;

                for (draw_buffers, 0..) |db, i| {
                    if (db == 0) continue;

                    // filter out unused attachments
                    for (interface.items[last_interface_match..]) |location| {
                        if (location == i) {
                            last_interface_match = i;
                            break;
                        }
                    } else continue;

                    // SAFETY: assigned right after
                    var t: gl.int = undefined;
                    gl.GetFramebufferAttachmentParameteriv(gl.DRAW_FRAMEBUFFER, db, gl.FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE, @ptrCast(&t));

                    if (t == gl.FRAMEBUFFER_DEFAULT) {
                        // TODO store the default framebuffer?
                        continue;
                    }

                    // SAFETY: assigned right after by OpenGL
                    var name: gl.int = undefined;
                    gl.GetFramebufferAttachmentParameteriv(gl.DRAW_FRAMEBUFFER, db, gl.FRAMEBUFFER_ATTACHMENT_OBJECT_NAME, @ptrCast(&name));

                    switch (t) {
                        gl.TEXTURE => {
                            var level: gl.int = gl.FALSE;
                            gl.GetFramebufferAttachmentParameteriv(
                                gl.DRAW_FRAMEBUFFER,
                                db,
                                gl.FRAMEBUFFER_ATTACHMENT_TEXTURE_LEVEL,
                                @ptrCast(&level),
                            );
                            var face: gl.int = gl.FALSE;
                            gl.GetFramebufferAttachmentParameteriv(
                                gl.DRAW_FRAMEBUFFER,
                                db,
                                gl.FRAMEBUFFER_ATTACHMENT_TEXTURE_CUBE_MAP_FACE,
                                @ptrCast(&face),
                            );
                            var layer: gl.int = gl.FALSE;
                            gl.GetFramebufferAttachmentParameteriv(
                                gl.DRAW_FRAMEBUFFER,
                                db,
                                gl.FRAMEBUFFER_ATTACHMENT_TEXTURE_LAYER,
                                @ptrCast(&layer),
                            );
                            var is_layered: gl.int = gl.FALSE;
                            gl.GetFramebufferAttachmentParameteriv(gl.DRAW_FRAMEBUFFER, db, gl.FRAMEBUFFER_ATTACHMENT_LAYERED, @ptrCast(&is_layered));

                            const target = c_state.tex_target.get(@intCast(name)) orelse continue;

                            copyTexture(
                                &textures,
                                &buffers,
                                target,
                                c_state,
                                @intCast(name),
                                level,
                                if (is_layered == gl.FALSE) layer else null,
                            ) catch continue;
                        },
                        gl.RENDERBUFFER => {
                            gl.BindRenderbuffer(gl.RENDERBUFFER, @intCast(name));

                            // SAFETY: assigned right below
                            var internal_format: gl.int = undefined;
                            gl.GetRenderbufferParameteriv(gl.RENDERBUFFER, gl.RENDERBUFFER_INTERNAL_FORMAT, (&internal_format)[0..1]);
                            // SAFETY: assigned right below
                            var samples: gl.int = undefined;
                            gl.GetRenderbufferParameteriv(gl.RENDERBUFFER, gl.RENDERBUFFER_SAMPLES, (&samples)[0..1]);

                            const size = getRenderBufferSize();

                            // SAFETY: assigned right below
                            var cache: gl.uint = undefined;
                            gl.GenRenderbuffers(1, (&cache)[0..1]);
                            gl.BindRenderbuffer(gl.RENDERBUFFER, cache);

                            if (samples > 0) {
                                gl.RenderbufferStorageMultisample(gl.RENDERBUFFER, samples, @intCast(internal_format), size[0], size[1]);
                            } else {
                                gl.RenderbufferStorage(gl.RENDERBUFFER, @intCast(internal_format), size[0], size[1]);
                            }

                            gl.CopyImageSubData(@intCast(name), gl.RENDERBUFFER, 0, 0, 0, 0, cache, gl.RENDERBUFFER, 0, 0, 0, 0, size[0], size[1], 1);
                            try renderbuffers.put(common.allocator, @intCast(name), cache);
                        },
                        else => {},
                    }
                }
            }

            return @This(){
                .textures = textures,
                .buffers = buffers,
                .renderbuffers = renderbuffers,
            };
        }

        pub fn copyBuffer(buffers: *ObjectCache, source: gl.uint) !void {
            gl.BindBuffer(gl.COPY_READ_BUFFER, source);

            var size: gl.int64 = 0;
            gl.GetBufferParameteri64v(gl.COPY_READ_BUFFER, gl.BUFFER_SIZE, @ptrCast(&size));
            if (size <= 0) return error.Size;

            // create a new buffer as a cache
            // TODO: do this only for writable buffers
            var cache: gl.uint = 0;
            gl.GenBuffers(1, (&cache)[0..1]);
            gl.BindBuffer(gl.COPY_WRITE_BUFFER, cache);
            gl.BufferData(gl.COPY_WRITE_BUFFER, @intCast(size), null, gl.STREAM_COPY);
            log.debug("Copying buffer {d} size {d} to cache {d}", .{ source, size, cache });

            gl.CopyBufferSubData(gl.COPY_READ_BUFFER, gl.COPY_WRITE_BUFFER, 0, 0, @intCast(size));
            try buffers.put(common.allocator, source, cache);
        }

        pub fn copyTexture(
            textures: *TextureCache,
            buffers: *ObjectCache,
            target: gl.@"enum",
            c_state: *ContextState,
            texture: gl.uint,
            level: gl.int,
            layer: ?gl.int,
        ) !void {
            if (textures.contains(.{ .name = texture, .layer = layer, .level = level })) return;
            if (textures.contains(.{ .name = texture, .layer = null, .level = level })) return;
            if (c_state.readbacks_cache.contains(texture)) return; // This is a Deshader internal readback texture

            if (target == gl.TEXTURE_BUFFER) {
                const buffer = c_state.tex_buffers.get(texture) orelse {
                    log.err("Could not find buffer for texture {d}", .{texture});
                    return error.NoBufferForTexture;
                };
                try copyBuffer(buffers, buffer);
            } else {
                gl.BindTexture(target, @intCast(texture));
                if (texture != 0) {
                    // SAFETY: assigned right after by OpenGL
                    var internal_format: gl.int = undefined;
                    gl.GetTexLevelParameteriv(target, level, gl.TEXTURE_INTERNAL_FORMAT, (&internal_format)[0..1]);
                    const format = internalFormatToFormat(@intCast(internal_format)) orelse return error.UnknownInternalFormat;

                    var cache: gl.uint = 0;
                    gl.GenTextures(1, (&cache)[0..1]);
                    const real_target = proxyToTarget(target) orelse return error.InvalidTarget;
                    glBindTexture(if (layer) |_| targetToLayer(real_target) orelse return error.NoLayerForTarget else real_target, cache);

                    const dim = getTextureSize(target, level);

                    log.debug("Copying texture {d} to cache {d}", .{ texture, cache });

                    switch (real_target) {
                        gl.TEXTURE_1D, gl.PROXY_TEXTURE_1D => {
                            glTexImage1D(real_target, 0, internal_format, dim[0], 0, format.format, format.t, null);
                            gl.CopyImageSubData(texture, target, 0, 0, 0, 0, cache, real_target, 0, 0, 0, 0, dim[0], 1, 1);
                        },
                        gl.TEXTURE_2D,
                        gl.PROXY_TEXTURE_2D,
                        gl.TEXTURE_2D_MULTISAMPLE,
                        gl.PROXY_TEXTURE_2D_MULTISAMPLE,
                        gl.TEXTURE_RECTANGLE,
                        gl.PROXY_TEXTURE_RECTANGLE,
                        gl.TEXTURE_1D_ARRAY,
                        gl.PROXY_TEXTURE_1D_ARRAY,
                        => {
                            // TODO use GL_TEXTURE_CUBEMAP_* to specify the face
                            if (layer) |l| {
                                glTexImage1D(real_target, 0, internal_format, dim[0], 0, format.format, format.t, null);
                                gl.CopyImageSubData(texture, target, 0, 0, l, 0, cache, real_target, 0, 0, 0, 0, dim[0], dim[1], 1);
                            } else {
                                glTexImage2D(real_target, 0, internal_format, dim[0], dim[1], 0, format.format, format.t, null);
                                gl.CopyImageSubData(texture, target, 0, 0, 0, 0, cache, real_target, 0, 0, 0, 0, dim[0], dim[1], 1);
                            }
                        },
                        gl.TEXTURE_3D,
                        gl.PROXY_TEXTURE_3D,
                        gl.TEXTURE_2D_MULTISAMPLE_ARRAY,
                        gl.PROXY_TEXTURE_2D_MULTISAMPLE_ARRAY,
                        gl.TEXTURE_2D_ARRAY,
                        gl.PROXY_TEXTURE_2D_ARRAY,
                        => {
                            if (layer) |l| {
                                // copy only one layer
                                glTexImage2D(real_target, 0, internal_format, dim[0], dim[1], 0, format.format, format.t, null);
                                gl.CopyImageSubData(texture, target, level, 0, 0, l, cache, real_target, level, 0, 0, 0, dim[0], dim[1], 1);
                            } else {
                                glTexImage3D(real_target, 0, internal_format, dim[0], dim[1], dim[2], 0, format.format, format.t, null);
                                gl.CopyImageSubData(texture, target, level, 0, 0, 0, cache, real_target, level, 0, 0, 0, dim[0], dim[1], dim[2]);
                            }
                        },
                        else => {
                            log.warn("Unsupported texture target for capture {x}", .{target});
                            return error.UnsupportedTextureTarget;
                        },
                    }

                    // TODO support copyTexImageXX

                    try textures.put(common.allocator, .{ .name = texture, .layer = layer, .level = level }, cache);
                }
            }
        }

        // TODO: reuse GL objects in cache
        pub fn deinit(self: *Memory) void {
            {
                var it = self.buffers.valueIterator();
                while (it.next()) |buffer| {
                    gl.DeleteBuffers(1, buffer[0..1]);
                }
            }
            self.buffers.deinit(common.allocator);

            {
                var it = self.renderbuffers.valueIterator();
                while (it.next()) |renderbuffer| {
                    gl.DeleteRenderbuffers(1, renderbuffer[0..1]);
                }
            }
            self.renderbuffers.deinit(common.allocator);

            {
                var it = self.textures.valueIterator();
                while (it.next()) |texture| {
                    gl.DeleteTextures(1, texture[0..1]);
                }
            }
            self.textures.deinit(common.allocator);
        }

        /// Converts image binding type to texture target
        pub fn imageToTarget(image: gl.@"enum") ?gl.@"enum" {
            return switch (image) {
                gl.IMAGE_1D, gl.INT_IMAGE_1D, gl.UNSIGNED_INT_IMAGE_1D => gl.TEXTURE_1D,
                gl.IMAGE_2D, gl.INT_IMAGE_2D, gl.UNSIGNED_INT_IMAGE_2D => gl.TEXTURE_2D,
                gl.IMAGE_3D, gl.INT_IMAGE_3D, gl.UNSIGNED_INT_IMAGE_3D => gl.TEXTURE_3D,
                gl.IMAGE_2D_RECT, gl.INT_IMAGE_2D_RECT, gl.UNSIGNED_INT_IMAGE_2D_RECT => gl.TEXTURE_RECTANGLE,
                gl.IMAGE_CUBE, gl.INT_IMAGE_CUBE, gl.UNSIGNED_INT_IMAGE_CUBE => gl.TEXTURE_CUBE_MAP,
                gl.IMAGE_BUFFER, gl.INT_IMAGE_BUFFER, gl.UNSIGNED_INT_IMAGE_BUFFER => gl.TEXTURE_BUFFER,
                gl.IMAGE_1D_ARRAY, gl.INT_IMAGE_1D_ARRAY, gl.UNSIGNED_INT_IMAGE_1D_ARRAY => gl.TEXTURE_1D_ARRAY,
                gl.IMAGE_2D_ARRAY, gl.INT_IMAGE_2D_ARRAY, gl.UNSIGNED_INT_IMAGE_2D_ARRAY => gl.TEXTURE_2D_ARRAY,
                gl.IMAGE_CUBE_MAP_ARRAY, gl.INT_IMAGE_CUBE_MAP_ARRAY, gl.UNSIGNED_INT_IMAGE_CUBE_MAP_ARRAY => gl.TEXTURE_CUBE_MAP_ARRAY,
                gl.IMAGE_2D_MULTISAMPLE, gl.INT_IMAGE_2D_MULTISAMPLE, gl.UNSIGNED_INT_IMAGE_2D_MULTISAMPLE => gl.TEXTURE_2D_MULTISAMPLE,
                gl.IMAGE_2D_MULTISAMPLE_ARRAY,
                gl.INT_IMAGE_2D_MULTISAMPLE_ARRAY,
                gl.UNSIGNED_INT_IMAGE_2D_MULTISAMPLE_ARRAY,
                => gl.TEXTURE_2D_MULTISAMPLE_ARRAY,
                else => null,
            };
        }

        pub fn proxyToTarget(proxy: gl.@"enum") ?gl.@"enum" {
            return switch (proxy) {
                gl.PROXY_TEXTURE_1D => gl.TEXTURE_1D,
                gl.PROXY_TEXTURE_2D => gl.TEXTURE_2D,
                gl.PROXY_TEXTURE_3D => gl.TEXTURE_3D,
                gl.PROXY_TEXTURE_CUBE_MAP => gl.TEXTURE_CUBE_MAP,
                gl.PROXY_TEXTURE_RECTANGLE => gl.TEXTURE_RECTANGLE,
                gl.PROXY_TEXTURE_2D_MULTISAMPLE => gl.TEXTURE_2D_MULTISAMPLE,
                gl.PROXY_TEXTURE_2D_MULTISAMPLE_ARRAY => gl.TEXTURE_2D_ARRAY,
                gl.PROXY_TEXTURE_CUBE_MAP_ARRAY => gl.TEXTURE_CUBE_MAP_ARRAY,
                else => null,
            };
        }

        pub fn restore(self: *const @This(), c_state: *ContextState) !void {
            // buffers
            {
                var it = self.buffers.iterator();
                while (it.next()) |buffer| {
                    gl.BindBuffer(gl.COPY_READ_BUFFER, buffer.value_ptr.*);
                    gl.BindBuffer(gl.COPY_WRITE_BUFFER, buffer.key_ptr.*);
                    // SAFETY: assigned right below by OpenGL
                    var size: gl.int64 = 0;
                    gl.GetBufferParameteri64v(gl.COPY_READ_BUFFER, gl.BUFFER_SIZE, @ptrCast(&size));
                    log.debug("Restoring buffer {d} size {d}", .{ buffer.key_ptr.*, size });

                    gl.CopyBufferSubData(gl.COPY_READ_BUFFER, gl.COPY_WRITE_BUFFER, 0, 0, @intCast(size));
                }
            }
            // textures
            {
                var it = self.textures.iterator();
                while (it.next()) |texture| {
                    const src_target = c_state.tex_target.get(texture.value_ptr.*).?;
                    const dst_target = c_state.tex_target.get(texture.key_ptr.name).?;

                    gl.BindTexture(src_target, texture.value_ptr.*);
                    const dim = getTextureSize(src_target, texture.key_ptr.level);

                    switch (src_target) {
                        gl.TEXTURE_1D => gl.CopyImageSubData(
                            texture.value_ptr.*,
                            src_target,
                            0,
                            0,
                            0,
                            0,
                            texture.key_ptr.name,
                            dst_target,
                            texture.key_ptr.level,
                            0,
                            0,
                            0,
                            dim[0],
                            1,
                            1,
                        ),
                        gl.TEXTURE_2D, gl.TEXTURE_1D_ARRAY, gl.TEXTURE_2D_MULTISAMPLE => {
                            gl.CopyImageSubData(
                                texture.value_ptr.*,
                                src_target,
                                0,
                                0,
                                0,
                                0,
                                texture.key_ptr.name,
                                dst_target,
                                texture.key_ptr.level,
                                0,
                                if (texture.key_ptr.layer) |layer| layer else 0,
                                0,
                                dim[0],
                                if (texture.key_ptr.layer) |_| 1 else dim[1],
                                1,
                            );
                        },
                        gl.TEXTURE_2D_ARRAY, gl.TEXTURE_2D_MULTISAMPLE_ARRAY, gl.TEXTURE_3D => {
                            gl.CopyImageSubData(
                                texture.value_ptr.*,
                                src_target,
                                0,
                                0,
                                0,
                                0,
                                texture.key_ptr.name,
                                dst_target,
                                texture.key_ptr.level,
                                0,
                                0,
                                if (texture.key_ptr.layer) |layer| layer else 0,
                                dim[0],
                                dim[1],
                                if (texture.key_ptr.layer) |_| 1 else dim[2],
                            );
                        },
                        else => unreachable,
                    }
                }
            }

            // renderbuffers
            {
                var it = self.renderbuffers.iterator();
                while (it.next()) |renderbuffer| {
                    gl.BindRenderbuffer(gl.RENDERBUFFER, renderbuffer.value_ptr.*);
                    const size = getRenderBufferSize();

                    gl.CopyImageSubData(
                        renderbuffer.value_ptr.*,
                        gl.RENDERBUFFER,
                        0,
                        0,
                        0,
                        0,
                        renderbuffer.key_ptr.*,
                        gl.RENDERBUFFER,
                        0,
                        0,
                        0,
                        0,
                        size[0],
                        size[1],
                        1,
                    );
                }
            }
        }

        pub fn targetToLayer(target: gl.@"enum") ?gl.@"enum" {
            return switch (target) {
                gl.TEXTURE_3D, gl.TEXTURE_2D_ARRAY, gl.TEXTURE_CUBE_MAP => gl.TEXTURE_2D,
                gl.TEXTURE_CUBE_MAP_ARRAY => gl.TEXTURE_CUBE_MAP,
                gl.TEXTURE_2D_MULTISAMPLE_ARRAY => gl.TEXTURE_2D_MULTISAMPLE,
                else => null,
            };
        }

        /// Maps object ref to its cached obejct ref
        pub const ObjectCache = std.AutoHashMapUnmanaged(gl.uint, gl.uint);
        pub const TextureCache = std.AutoHashMapUnmanaged(TextureOrLayer, gl.uint);
        pub const TextureOrLayer = struct {
            name: gl.uint,
            layer: ?gl.int,
            level: gl.int,
        };
        pub const Texture = struct {
            binding_type: gl.@"enum",
            target: gl.@"enum",
            dimensions: usize,
        };
    };

    /// (un)pack parameters
    const Pack = struct {
        swap_bytes: bool,
        lsb_first: bool,
        row_length: gl.int,
        image_height: gl.int,
        skip_rows: gl.int,
        skip_pixels: gl.int,
        skip_images: gl.int,
        alignment: gl.int,
    };

    fn getGlParams(comptime Schema: type, comptime prefix: String) Schema {
        // SAFETY: assigned right after by OpenGL
        var result: Schema = undefined;
        const schema_info = @typeInfo(Schema).@"struct";
        inline for (schema_info.field_names, schema_info.field_types) |field_name, field_type| {
            const f = &@field(result, field_name);
            comptime var enum_name: [field_name.len]u8 = undefined;
            _ = comptime std.ascii.upperString(&enum_name, field_name);
            switch (field_type) {
                gl.int => gl.GetIntegerv(@field(gl, prefix ++ enum_name), @ptrCast(f)),
                gl.boolean => gl.GetBooleanv(@field(gl, prefix ++ enum_name), @ptrCast(f)),
                else => {},
            }
        }
        return result;
    }

    fn getGroupSizes() [3]gl.int {
        // SAFETY: assigned right below
        var program_ref: gl.uint = undefined;
        gl.GetIntegerv(gl.CURRENT_PROGRAM, @ptrCast(&program_ref)); // GL API is stupid and uses GLint for GLuint
        // SAFETY: assigned right below
        var group_sizes: [3]gl.int = undefined;
        gl.GetProgramiv(program_ref, gl.COMPUTE_WORK_GROUP_SIZE, &group_sizes);
        return group_sizes;
    }

    /// Query the output interface of the last shader in the pipeline. This is normally the fragment shader.
    ///
    /// The returned list is sorted increasingly.
    pub fn getOutputInterface(program: gl.uint) !std.ArrayListUnmanaged(usize) {
        var out_interface = std.ArrayListUnmanaged(usize).empty;
        // SAFETY: assigned right after by OpenGL
        var count: gl.int = undefined;
        gl.GetProgramInterfaceiv(program, gl.PROGRAM_OUTPUT, gl.ACTIVE_RESOURCES, @ptrCast(&count));
        // SAFETY: assigned right after by OpenGL
        var max_length: gl.int = undefined;
        gl.GetProgramInterfaceiv(program, gl.PROGRAM_OUTPUT, gl.MAX_NAME_LENGTH, @ptrCast(&max_length));
        if (max_length <= 0) return out_interface;
        // filter out used outputs
        {
            var i: gl.uint = 0;
            var name = try common.allocator.allocSentinel(gl.char, @intCast(max_length - 1), 0);
            defer {
                name.len = @intCast(max_length - 1);
                common.allocator.free(name);
            }
            while (i < count) : (i += 1) {
                gl.GetProgramResourceName(program, gl.PROGRAM_OUTPUT, i, max_length, @ptrCast(&name.len), name.ptr);
                if (gl.GetError() == gl.NO_ERROR and !std.mem.startsWith(u8, name, Processor.templates.prefix)) {
                    const location: gl.int = gl.GetProgramResourceLocation(program, gl.PROGRAM_OUTPUT, name.ptr);
                    // is negative on error (program has compile errors...)
                    if (location >= 0) {
                        try out_interface.append(common.allocator, @intCast(location));
                    }
                }
            }
        }
        std.sort.heap(usize, out_interface.items, {}, std.sort.asc(usize));
        return out_interface;
    }

    // The renderbuffer must be bound to the target GL_RENDERBUFFER
    pub fn getRenderBufferSize() [2]gl.int {
        // SAFETY: assigned right below
        var width: gl.int = undefined;
        // SAFETY: assigned right below
        var height: gl.int = undefined;
        gl.GetRenderbufferParameteriv(gl.RENDERBUFFER, gl.RENDERBUFFER_WIDTH, (&width)[0..1]);
        gl.GetRenderbufferParameteriv(gl.RENDERBUFFER, gl.RENDERBUFFER_HEIGHT, (&height)[0..1]);

        return [2]gl.int{ width, height };
    }

    pub fn getTextureSize(target: gl.@"enum", level: gl.int) [3]gl.int {
        // SAFETY: assigned right after by OpenGL
        var width: gl.int = undefined;
        gl.GetTexLevelParameteriv(target, level, gl.TEXTURE_WIDTH, (&width)[0..1]);
        // SAFETY: assigned right after by OpenGL
        var height: gl.int = undefined;
        gl.GetTexLevelParameteriv(target, level, gl.TEXTURE_HEIGHT, (&height)[0..1]);
        // SAFETY: assigned right after by OpenGL
        var depth: gl.int = undefined;
        gl.GetTexLevelParameteriv(target, level, gl.TEXTURE_DEPTH, (&depth)[0..1]);

        return [3]gl.int{ width, height, depth };
    }

    fn restoreGlParams(
        comptime Schema: type,
        source: Schema,
        comptime options: struct { function: String, prefix: String },
    ) void {
        const schema_info = @typeInfo(Schema).@"struct";
        inline for (schema_info.field_names, schema_info.field_types) |field_name, field_type| {
            const f = @field(source, field_name);
            comptime var enum_name: [field_name.len]u8 = undefined;
            _ = comptime std.ascii.upperString(&enum_name, field_name);
            const gl_function = @field(gl, options.function);
            switch (field_type) {
                gl.int => gl_function(@field(gl, options.prefix ++ enum_name), f),
                gl.boolean => gl_function(@field(gl, options.prefix ++ enum_name), @intFromBool(f)),
                else => {},
            }
        }
    }

    fn capture(c_state: *ContextState, program: *const frontend.Shader.Program) !@This() {
        //
        // Other configurations
        //
        var draw_buffers: [32]c_uint = @splat(0);
        var draw_buffers_len: c_uint = 0;

        for (program.stages.values()) |stage| {
            const shader_stage = stage.stage;

            switch (shader_stage) {
                .gl_fragment, .vk_fragment => {
                    // get GL_DRAW_BUFFERi
                    // SAFETY: assigned right after by OpenGL
                    var max_draw_buffers: gl.uint = undefined;
                    gl.GetIntegerv(gl.MAX_DRAW_BUFFERS, @ptrCast(&max_draw_buffers));
                    {
                        var i: gl.@"enum" = 0;
                        while (i < max_draw_buffers) : (i += 1) {
                            // SAFETY: assigned right after by OpenGL
                            var previous: gl.@"enum" = undefined;
                            gl.GetIntegerv(gl.DRAW_BUFFER0 + i, @ptrCast(&previous));
                            switch (previous) {
                                gl.BACK => {
                                    draw_buffers[i] = gl.BACK_LEFT;
                                    draw_buffers_len = i + 1;
                                },
                                gl.FRONT => {
                                    draw_buffers[i] = gl.FRONT_LEFT;
                                    draw_buffers_len = i + 1;
                                },
                                gl.FRONT_AND_BACK => {
                                    draw_buffers[i] = gl.BACK_LEFT;
                                    draw_buffers_len = i + 1;
                                },
                                gl.LEFT => {
                                    draw_buffers[i] = gl.FRONT_LEFT;
                                    draw_buffers_len = i + 1;
                                },
                                gl.RIGHT => {
                                    draw_buffers[i] = gl.FRONT_RIGHT;
                                    draw_buffers_len = i + 1;
                                },
                                gl.NONE => draw_buffers[i] = previous,
                                else => {
                                    draw_buffers[i] = previous;
                                    draw_buffers_len = i + 1;
                                },
                            }
                        }
                    }
                },
                else => {},
            }
        }

        return Snapshot{
            .ab = getUinteger(gl.ARRAY_BUFFER_BINDING) catch 0,
            .draw_buffers = draw_buffers,
            .draw_buffers_len = draw_buffers_len,
            .pack = getGlParams(Pack, "PACK_"),
            .unpack = getGlParams(Pack, "UNPACK_"),

            .memory = try Memory.capture(c_state, program, &draw_buffers),
            //
            // Bindings
            //
            .copy_read = getUinteger(gl.COPY_READ_BUFFER_BINDING) catch 0,
            .copy_write = getUinteger(gl.COPY_WRITE_BUFFER_BINDING) catch 0,
            .ebo = getUinteger(gl.ELEMENT_ARRAY_BUFFER_BINDING) catch 0,
            .pixel_pack_buffer = getUinteger(gl.PIXEL_PACK_BUFFER_BINDING) catch 0,
            .read_buffer = getUinteger(gl.READ_BUFFER) catch 0,
            .fbo = getUinteger(gl.FRAMEBUFFER_BINDING) catch 0,
            .read_fbo = getUinteger(gl.READ_FRAMEBUFFER_BINDING) catch 0,
            .rbo = getUinteger(gl.RENDERBUFFER_BINDING) catch 0,
            .ssbo = getUinteger(gl.SHADER_STORAGE_BUFFER_BINDING) catch 0,
            .vao = getUinteger(gl.VERTEX_ARRAY_BINDING) catch 0,
        };
    }

    fn bindEssential(self: *const Snapshot) void {
        gl.BindBuffer(gl.ARRAY_BUFFER, self.ab);
        gl.BindBuffer(gl.ELEMENT_ARRAY_BUFFER, self.ebo);
        gl.BindVertexArray(self.vao);
    }

    fn deinit(self: *Snapshot) void {
        self.memory.deinit();
    }

    /// Restores the state of the backend to the state it was at the time of `Snapshot.capture`.
    fn restore(snapshot: *const Snapshot, c_state: *ContextState) !void {
        try snapshot.memory.restore(c_state);

        gl.DrawBuffers(@intCast(snapshot.draw_buffers_len), &snapshot.draw_buffers);
        gl.ReadBuffer(snapshot.read_fbo);

        // restore the previous framebuffer binding
        gl.BindFramebuffer(gl.DRAW_FRAMEBUFFER, snapshot.fbo);
        gl.BindFramebuffer(gl.READ_FRAMEBUFFER, snapshot.read_fbo);
        gl.BindRenderbuffer(gl.RENDERBUFFER, snapshot.rbo);
        gl.BindBuffer(gl.PIXEL_PACK_BUFFER, snapshot.pixel_pack_buffer);

        // (un)pack parameters
        restoreGlParams(Pack, snapshot.pack, .{ .function = "PixelStorei", .prefix = "PACK_" });
        restoreGlParams(Pack, snapshot.unpack, .{ .function = "PixelStorei", .prefix = "UNPACK_" });

        snapshot.bindEssential();
    }
};

fn dispatchDebugCompute(
    comptime instrument_func: anytype,
    i_args: anytype,
    comptime dispatch_func: anytype,
    d_args: anytype,
) void {
    // SAFETY: assigned right after by OpenGL
    var program_ref: gl.uint = undefined;
    gl.GetIntegerv(gl.CURRENT_PROGRAM, @ptrCast(&program_ref)); // GL API is stupid and uses GLint for GLuint

    if (program_ref != 0) blk: {
        if (current.Programs.all.get(@fromBackingInt(@intCast(program_ref)))) |program| {
            var general_params = getGeneralParams(program_ref) catch |err| {
                log.err("Failed to get general params for dispatch call {} at {?}", .{ err, @errorReturnTrace() });
                break :blk;
            };
            defer general_params.used_buffers.deinit(common.allocator);
            dispatchDebugImpl(program, instrument_func, i_args ++ .{ program, general_params }, dispatch_func, d_args, false) catch |err| {
                log.err("Failed to process instrumentation: {}\n{}", .{ err, @errorReturnTrace() orelse &common.null_trace });
            };
            return;
        } else {
            log.err("Program {x} not found in database", .{program_ref});
        }
    } else {
        log.info("No program bound for dispatch call", .{});
    }

    // At this point, the instrumentation was not possible, so just call the original function
    @call(.auto, dispatch_func, d_args);
}

fn dispatchDebugDraw(
    comptime instrument_func: anytype,
    i_args: anytype,
    comptime dispatch_func: anytype,
    d_args: anytype,
) void {
    // SAFETY: assigned right after by OpenGL
    var program_ref: gl.uint = undefined;
    gl.GetIntegerv(gl.CURRENT_PROGRAM, @ptrCast(&program_ref)); // GL API is stupid and uses GLint for GLuint

    if (program_ref != 0) blk: {
        if (current.Programs.all.get(@fromBackingInt(@intCast(program_ref)))) |program| {
            var context_params = getContextParams(program) catch |err| {
                log.err("Failed to get general params for dispatch call {} at {?}", .{ err, @errorReturnTrace() });
                break :blk;
            };

            defer context_params.deinit(common.allocator);
            dispatchDebugImpl(program, instrument_func, i_args ++ .{ program, context_params }, dispatch_func, d_args, true) catch |err| {
                log.err("Failed to process instrumentation: {}\n{}", .{ err, @errorReturnTrace() orelse &common.null_trace });
            };
            return;
        } else {
            log.err("Program {x} not found in database", .{program_ref});
        }
    } else {
        log.info("No program bound for dispatch call", .{});
    }
}

/// The core of Debugging Loop implementation
///
/// - Find currently bound program
/// - Instrumentation
///     - Instruct the Instrumentation Runtime Frontend to perform the instrumentation of the program
///         - It calls Instrumentation Processor, which calls Instrument Processors for each shader stage
///     - Instrument Processors will
///         - Add debug outputs to the shaders (framebuffer attachments, buffers)
///         - Rewrite shader code to write into the debug outputs
/// - Dispatch debugging draw calls and read the outputs while a breakpoint or a step is reached
/// - Call the original draw call
/// - Repeat...
fn dispatchDebugImpl(
    program: *frontend.Shader.Program,
    comptime instrument_func: anytype,
    i_args: anytype,
    comptime dispatch_func: anytype,
    d_args: anytype,
    comptime xfb: bool,
) !void {
    const c_state = state.getPtr(current.context).?;
    var snapshot = try Snapshot.capture(c_state, program);
    defer snapshot.deinit();
    while (true) {
        current.user_action = false;

        // Instrument the currently bound program
        const instrumentation: decls.instrumentation.Result = try @call(.auto, instrument_func, i_args);

        // Prepare Output Storages and Readbacks, also call `onBeforeDraw` Instrumentation Clients phase
        const platform = try prepareStorage(instrumentation, snapshot);

        if (xfb) {
            beginQueries();
        }
        snapshot.bindEssential();
        // Run the original draw/compute function
        @call(.auto, dispatch_func, d_args);
        if (xfb) {
            endQueries();
        }

        try processOutput(instrumentation, platform);
        c_state.processEvents();

        if (current.user_action) {
            try snapshot.restore(c_state);
        } else {
            break;
        }
    }
    // revert memory and bindings to the state as it was at the beginning of the draw call
    log.debug("Restoring pipeline shapshot for {}", .{program.ref});
    for (current.instrument_clients.items) |*instrument| {
        if (instrument.onRestore) |onRestore| {
            const r = onRestore(current.toOpaque(), program.toOpaque());

            if (r != 0) {
                log.err("Instrumentation backend onRestore failed with result {d} at {?}", .{ r, @errorReturnTrace() });
            }
        }
    }
    // clear the readback buffers with "zero" flag
    for (program.stages.values()) |stage| {
        if (stage.state) |st| for (st.channels.out.keys(), st.channels.out.values()) |key, channel| {
            if (channel.zero and channel.location == .buffer) if (c_state.readbacks.getPtr(key)) |rb| {
                clearReadbackBuffer(rb);
            };
        };
    }
    try snapshot.restore(c_state);

    // Run the original draw/compute function without the instrumentation
    @call(.auto, dispatch_func, d_args);
}

fn instrumentDraw(
    vertices: gl.int,
    instances: gl.sizei,
    program: *frontend.Shader.Program,
    params: frontend.Shader.Program.State.Params.Context,
) !decls.instrumentation.Result {
    return program.instrument(current, .{
        .vertices = @intCast(vertices),
        .instances = @intCast(instances),
        .compute = [_]usize{ 0, 0, 0, 0, 0, 0 },
        .context = params,
    });
}

fn instrumentCompute(sizes: [6]usize, program: *frontend.Shader.Program, general_params: GeneralParams) !decls.instrumentation.Result {
    var empty = std.ArrayListUnmanaged(usize).empty;
    defer empty.deinit(common.allocator);
    const c_state = state.getPtr(current.context).?;
    return program.instrument(current, .{
        .vertices = 0,
        .instances = 0,
        .compute = sizes,
        .context = .{
            .used_buffers = general_params.used_buffers,
            .used_interface = empty,
            .max_attachments = 0,
            .max_buffers = @intCast(c_state.max.buffers),
            .max_xfb = 0,
            .screen = [_]usize{ 0, 0 },
            .search_paths = if (state.getPtr(current.context)) |s| s.search_paths else null,
        },
    });
}

const PlatformFormat = struct {
    format: gl.@"enum",
    type: gl.@"enum",
    internal_format: gl.int,
};

/// Converts texture/vertex attribute format to GL "format", "type" and "internal format", which can be further used by TexImage2D
fn formatToPlatform(format: Processor.OutputStorage.Location.Format) PlatformFormat {
    return switch (format) {
        .@"4F32" => .{
            .format = gl.RGBA,
            .type = gl.FLOAT,
            .internal_format = gl.RGBA32F,
        },
        .@"3F32" => .{
            .format = gl.RGB,
            .type = gl.FLOAT,
            .internal_format = gl.RGB32F,
        },
        .@"2F32" => .{
            .format = gl.RG,
            .type = gl.FLOAT,
            .internal_format = gl.RG32F,
        },
        .@"1F32" => .{
            .format = gl.RED,
            .type = gl.FLOAT,
            .internal_format = gl.R32F,
        },
        .@"4F16" => .{
            .format = gl.RGBA,
            .type = gl.HALF_FLOAT,
            .internal_format = gl.RGBA16F,
        },
        .@"3F16" => .{
            .format = gl.RGB,
            .type = gl.HALF_FLOAT,
            .internal_format = gl.RGB16F,
        },
        .@"2F16" => .{
            .format = gl.RG,
            .type = gl.HALF_FLOAT,
            .internal_format = gl.RG16F,
        },
        .@"1F16" => .{
            .format = gl.RED,
            .type = gl.HALF_FLOAT,
            .internal_format = gl.R16F,
        },
        .@"4F8" => .{
            .format = gl.RGBA,
            .type = gl.FLOAT,
            .internal_format = gl.RGBA8,
        },
        .@"3F8" => .{
            .format = gl.RGB,
            .type = gl.FLOAT,
            .internal_format = gl.RGB8,
        },
        .@"2F8" => .{
            .format = gl.RG,
            .type = gl.FLOAT,
            .internal_format = gl.RG8,
        },
        .@"1F8" => .{
            .format = gl.RED,
            .type = gl.FLOAT,
            .internal_format = gl.R8,
        },
        .@"4U8" => .{
            .format = gl.RGBA,
            .type = gl.UNSIGNED_BYTE,
            .internal_format = gl.RGBA8UI,
        },
        .@"3U8" => .{
            .format = gl.RGB,
            .type = gl.UNSIGNED_BYTE,
            .internal_format = gl.RGB8UI,
        },
        .@"2U8" => .{
            .format = gl.RG,
            .type = gl.UNSIGNED_BYTE,
            .internal_format = gl.RG8UI,
        },
        .@"1U8" => .{
            .format = gl.RED,
            .type = gl.UNSIGNED_BYTE,
            .internal_format = gl.R8UI,
        },
        .@"4U32" => .{
            .format = gl.RGBA_INTEGER,
            .type = gl.UNSIGNED_INT,
            .internal_format = gl.RGBA32UI,
        },
        .@"3U32" => .{
            .format = gl.RGB_INTEGER,
            .type = gl.UNSIGNED_INT,
            .internal_format = gl.RGB32UI,
        },
        .@"2U32" => .{
            .format = gl.RG_INTEGER,
            .type = gl.UNSIGNED_INT,
            .internal_format = gl.RG32UI,
        },
        .@"1U32" => .{
            .format = gl.RED_INTEGER,
            .type = gl.UNSIGNED_INT,
            .internal_format = gl.R32UI,
        },
        .@"4I32" => .{
            .format = gl.RGBA_INTEGER,
            .type = gl.INT,
            .internal_format = gl.RGBA32I,
        },
        .@"3I32" => .{
            .format = gl.RGB_INTEGER,
            .type = gl.INT,
            .internal_format = gl.RGB32I,
        },
        .@"2I32" => .{
            .format = gl.RG_INTEGER,
            .type = gl.INT,
            .internal_format = gl.RG32I,
        },
        .@"1I32" => .{
            .format = gl.RED_INTEGER,
            .type = gl.INT,
            .internal_format = gl.R32I,
        },
        .@"1I8" => .{
            .format = gl.RED_INTEGER,
            .type = gl.BYTE,
            .internal_format = gl.R8I,
        },
        .@"2I8" => .{
            .format = gl.RG_INTEGER,
            .type = gl.BYTE,
            .internal_format = gl.RG8I,
        },
        .@"3I8" => .{
            .format = gl.RGB_INTEGER,
            .type = gl.BYTE,
            .internal_format = gl.RGB8I,
        },
        .@"4I8" => .{
            .format = gl.RGBA_INTEGER,
            .type = gl.BYTE,
            .internal_format = gl.RGBA8I,
        },
        .@"1U16" => .{
            .format = gl.RED_INTEGER,
            .type = gl.UNSIGNED_SHORT,
            .internal_format = gl.R16UI,
        },
        .@"2U16" => .{
            .format = gl.RG_INTEGER,
            .type = gl.UNSIGNED_SHORT,
            .internal_format = gl.RG16UI,
        },
        .@"3U16" => .{
            .format = gl.RGB_INTEGER,
            .type = gl.UNSIGNED_SHORT,
            .internal_format = gl.RGB16UI,
        },
        .@"4U16" => .{
            .format = gl.RGBA_INTEGER,
            .type = gl.UNSIGNED_SHORT,
            .internal_format = gl.RGBA16UI,
        },
        .@"1I16" => .{
            .format = gl.RED_INTEGER,
            .type = gl.SHORT,
            .internal_format = gl.R16I,
        },
        .@"2I16" => .{
            .format = gl.RG_INTEGER,
            .type = gl.SHORT,
            .internal_format = gl.RG16I,
        },
        .@"3I16" => .{
            .format = gl.RGB_INTEGER,
            .type = gl.SHORT,
            .internal_format = gl.RGB16I,
        },
        .@"4I16" => .{
            .format = gl.RGBA_INTEGER,
            .type = gl.SHORT,
            .internal_format = gl.RGBA16I,
        },
    };
}

fn internalFormatToFormat(internal_format: gl.@"enum") ?struct {
    format: gl.@"enum",
    t: gl.@"enum",
    pixel_size: usize,
} {
    return switch (internal_format) {
        gl.R8 => .{ .format = gl.RED, .t = gl.UNSIGNED_BYTE, .pixel_size = 1 },
        gl.R8_SNORM => .{ .format = gl.RED, .t = gl.BYTE, .pixel_size = 1 },
        gl.R16 => .{ .format = gl.RED, .t = gl.UNSIGNED_SHORT, .pixel_size = 2 },
        gl.R16_SNORM => .{ .format = gl.RED, .t = gl.SHORT, .pixel_size = 2 },
        gl.RG8 => .{ .format = gl.RG, .t = gl.UNSIGNED_BYTE, .pixel_size = 2 },
        gl.RG8_SNORM => .{ .format = gl.RG, .t = gl.BYTE, .pixel_size = 2 },
        gl.RG16 => .{ .format = gl.RG, .t = gl.UNSIGNED_SHORT, .pixel_size = 4 },
        gl.RG16_SNORM => .{ .format = gl.RG, .t = gl.SHORT, .pixel_size = 4 },
        gl.RGB8 => .{ .format = gl.RGB, .t = gl.UNSIGNED_BYTE, .pixel_size = 3 },
        gl.RGB8_SNORM => .{ .format = gl.RGB, .t = gl.BYTE, .pixel_size = 3 },
        gl.RGB16 => .{ .format = gl.RGB, .t = gl.UNSIGNED_SHORT, .pixel_size = 6 },
        gl.RGB16_SNORM => .{ .format = gl.RGB, .t = gl.SHORT, .pixel_size = 6 },
        gl.RGBA8 => .{ .format = gl.RGBA, .t = gl.UNSIGNED_BYTE, .pixel_size = 4 },
        gl.RGBA8_SNORM => .{ .format = gl.RGBA, .t = gl.BYTE, .pixel_size = 4 },
        gl.RGB10_A2 => .{ .format = gl.RGBA, .t = gl.UNSIGNED_INT_2_10_10_10_REV, .pixel_size = 4 },
        gl.R3_G3_B2 => .{ .format = gl.RGB, .t = gl.UNSIGNED_BYTE_3_3_2, .pixel_size = 1 },
        gl.RGB9_E5 => .{ .format = gl.RGB, .t = gl.UNSIGNED_INT_5_9_9_9_REV, .pixel_size = 4 },
        gl.RGBA16 => .{ .format = gl.RGBA, .t = gl.UNSIGNED_SHORT, .pixel_size = 8 },
        gl.RGBA16_SNORM => .{ .format = gl.RGBA, .t = gl.SHORT, .pixel_size = 8 },
        gl.RGBA32I => .{ .format = gl.RGBA, .t = gl.INT, .pixel_size = 16 },
        gl.RGBA32UI => .{ .format = gl.RGBA, .t = gl.UNSIGNED_INT, .pixel_size = 16 },
        gl.RGBA16F => .{ .format = gl.RGBA, .t = gl.HALF_FLOAT, .pixel_size = 8 },
        gl.DEPTH_COMPONENT => .{ .format = gl.DEPTH_COMPONENT, .t = gl.UNSIGNED_INT, .pixel_size = 4 },
        gl.DEPTH_COMPONENT16 => .{ .format = gl.DEPTH_COMPONENT, .t = gl.UNSIGNED_SHORT, .pixel_size = 2 },
        gl.DEPTH_COMPONENT24 => .{ .format = gl.DEPTH_COMPONENT, .t = gl.UNSIGNED_INT, .pixel_size = 4 },
        gl.DEPTH_COMPONENT32F => .{ .format = gl.DEPTH_COMPONENT, .t = gl.FLOAT, .pixel_size = 4 },
        gl.DEPTH24_STENCIL8 => .{ .format = gl.DEPTH_STENCIL, .t = gl.UNSIGNED_INT_24_8, .pixel_size = 4 },
        gl.DEPTH32F_STENCIL8 => .{ .format = gl.DEPTH_STENCIL, .t = gl.FLOAT_32_UNSIGNED_INT_24_8_REV, .pixel_size = 5 },
        gl.SRGB8 => .{ .format = gl.RGB, .t = gl.UNSIGNED_BYTE, .pixel_size = 3 },
        gl.SRGB8_ALPHA8 => .{ .format = gl.RGBA, .t = gl.UNSIGNED_BYTE, .pixel_size = 4 },
        gl.R16F => .{ .format = gl.RED, .t = gl.HALF_FLOAT, .pixel_size = 2 },
        gl.RG16F => .{ .format = gl.RG, .t = gl.HALF_FLOAT, .pixel_size = 4 },
        gl.RGB16F => .{ .format = gl.RGB, .t = gl.HALF_FLOAT, .pixel_size = 6 },
        gl.R32F => .{ .format = gl.RED, .t = gl.FLOAT, .pixel_size = 4 },
        gl.RG32F => .{ .format = gl.RG, .t = gl.FLOAT, .pixel_size = 8 },
        gl.RGB32F => .{ .format = gl.RGB, .t = gl.FLOAT, .pixel_size = 12 },
        gl.RGBA32F => .{ .format = gl.RGBA, .t = gl.FLOAT, .pixel_size = 16 },
        gl.R11F_G11F_B10F => .{ .format = gl.RGB, .t = gl.UNSIGNED_INT_10F_11F_11F_REV, .pixel_size = 4 },
        gl.R8I => .{ .format = gl.RED, .t = gl.BYTE, .pixel_size = 1 },
        gl.R8UI => .{ .format = gl.RED, .t = gl.UNSIGNED_BYTE, .pixel_size = 1 },
        gl.R16I => .{ .format = gl.RED, .t = gl.SHORT, .pixel_size = 2 },
        gl.R16UI => .{ .format = gl.RED, .t = gl.UNSIGNED_SHORT, .pixel_size = 2 },
        gl.R32I => .{ .format = gl.RED, .t = gl.INT, .pixel_size = 4 },
        gl.R32UI => .{ .format = gl.RED, .t = gl.UNSIGNED_INT, .pixel_size = 4 },
        gl.RG8I => .{ .format = gl.RG, .t = gl.BYTE, .pixel_size = 2 },
        gl.RG8UI => .{ .format = gl.RG, .t = gl.UNSIGNED_BYTE, .pixel_size = 2 },
        gl.RG16I => .{ .format = gl.RG, .t = gl.SHORT, .pixel_size = 4 },
        gl.RG16UI => .{ .format = gl.RG, .t = gl.UNSIGNED_SHORT, .pixel_size = 4 },
        gl.RG32I => .{ .format = gl.RG, .t = gl.INT, .pixel_size = 8 },
        gl.RG32UI => .{ .format = gl.RG, .t = gl.UNSIGNED_INT, .pixel_size = 8 },
        gl.RGB8I => .{ .format = gl.RGB, .t = gl.BYTE, .pixel_size = 3 },
        gl.RGB8UI => .{ .format = gl.RGB, .t = gl.UNSIGNED_BYTE, .pixel_size = 3 },
        gl.RGB16I => .{ .format = gl.RGB, .t = gl.SHORT, .pixel_size = 6 },
        gl.RGB16UI => .{ .format = gl.RGB, .t = gl.UNSIGNED_SHORT, .pixel_size = 6 },
        gl.RGB32I => .{ .format = gl.RGB, .t = gl.INT, .pixel_size = 12 },
        gl.RGB32UI => .{ .format = gl.RGB, .t = gl.UNSIGNED_INT, .pixel_size = 12 },
        gl.RGBA8I => .{ .format = gl.RGBA, .t = gl.BYTE, .pixel_size = 4 },
        gl.RGBA8UI => .{ .format = gl.RGBA, .t = gl.UNSIGNED_BYTE, .pixel_size = 4 },
        gl.RGBA16I => .{ .format = gl.RGBA, .t = gl.SHORT, .pixel_size = 8 },
        gl.RGBA16UI => .{ .format = gl.RGBA, .t = gl.UNSIGNED_SHORT, .pixel_size = 8 },
        gl.COMPRESSED_RED => .{ .format = gl.RED, .t = gl.UNSIGNED_BYTE, .pixel_size = 1 },
        gl.COMPRESSED_RG => .{ .format = gl.RG, .t = gl.UNSIGNED_BYTE, .pixel_size = 2 },
        gl.COMPRESSED_RGB => .{ .format = gl.RGB, .t = gl.UNSIGNED_BYTE, .pixel_size = 3 },
        gl.COMPRESSED_RGBA => .{ .format = gl.RGBA, .t = gl.UNSIGNED_BYTE, .pixel_size = 4 },
        gl.COMPRESSED_SRGB => .{ .format = gl.RGB, .t = gl.UNSIGNED_BYTE, .pixel_size = 3 },
        gl.COMPRESSED_SRGB_ALPHA => .{ .format = gl.RGBA, .t = gl.UNSIGNED_BYTE, .pixel_size = 4 },
        gl.COMPRESSED_RED_RGTC1 => .{ .format = gl.RED, .t = gl.UNSIGNED_BYTE, .pixel_size = 1 },
        gl.COMPRESSED_SIGNED_RED_RGTC1 => .{ .format = gl.RED, .t = gl.BYTE, .pixel_size = 1 },
        gl.COMPRESSED_RG_RGTC2 => .{ .format = gl.RG, .t = gl.UNSIGNED_BYTE, .pixel_size = 2 },
        gl.COMPRESSED_SIGNED_RG_RGTC2 => .{ .format = gl.RG, .t = gl.BYTE, .pixel_size = 2 },
        gl.COMPRESSED_RGBA_BPTC_UNORM => .{ .format = gl.RGBA, .t = gl.UNSIGNED_BYTE, .pixel_size = 4 },
        gl.COMPRESSED_SRGB_ALPHA_BPTC_UNORM => .{ .format = gl.RGBA, .t = gl.UNSIGNED_BYTE, .pixel_size = 4 },
        gl.COMPRESSED_RGB_BPTC_SIGNED_FLOAT => .{ .format = gl.RGB, .t = gl.FLOAT, .pixel_size = 12 },
        gl.COMPRESSED_RGB_BPTC_UNSIGNED_FLOAT => .{ .format = gl.RGB, .t = gl.UNSIGNED_INT, .pixel_size = 12 },
        else => null,
    };
}

/// Prepare debug output buffers for instrumented shaders execution and `Readbacks` for reading their contents on the CPU side.
fn prepareStorage(instrumentation: decls.instrumentation.Result, snapshot: Snapshot) !decls.instrumentation.PlatformParamsGL {
    // TODO do not perform this when no instrumentation occured
    if (instrumentation.instrumented) {
        if (commands.instance) |comm| {
            try comm.sendEvent(.{ .invalidated = debug.InvalidatedEvent{ .areas = &.{debug.InvalidatedEvent.Areas.threads} } });
        }
    }
    const c_state = state.getPtr(current.context) orelse return error.NoState;
    var draw_buffers: [32]gl.@"enum" = @splat(gl.NONE);
    @memcpy(draw_buffers[0..snapshot.draw_buffers_len], snapshot.draw_buffers[0..snapshot.draw_buffers_len]);
    var draw_buffers_len = snapshot.draw_buffers_len;

    // TODO some intelligent memory re-using alogrithm
    // All refs that will be encountered in some stage's OutputStorage readback definition will be deleted from this map
    var unused_readback_refs = std.AutoArrayHashMapUnmanaged(decls.types.PlatformRef, void).empty;
    try unused_readback_refs.ensureTotalCapacity(common.allocator, c_state.readbacks_cache.count());
    defer unused_readback_refs.deinit(common.allocator);
    for (c_state.readbacks_cache.keys()) |k| {
        _ = unused_readback_refs.getOrPutAssumeCapacity(k);
    }

    // SAFETY: assigned in the loop (maybe)
    var result: decls.instrumentation.PlatformParamsGL = undefined;
    const program = frontend.Shader.Program.fromOpaque(instrumentation.program);
    const p_state = &program.state.?;
    for (program.stages.values()) |stage| { // for each shader stage (in random order)
        var instr_state = stage.state orelse continue;
        //
        // Prepare storages and readbacks
        //
        for (instr_state.channels.out.keys(), instr_state.channels.out.values()) |key, stor| {
            const readback = try c_state.readbacks.getOrPut(common.allocator, key);
            const create_storage = if (readback.found_existing) blk: {
                // Reallocate stale readback buffer
                if (c_state.getCachedReadback(readback.value_ptr.ref).?.data.len != stor.size) {
                    readback.value_ptr.data = try common.resize(common.allocator, readback.value_ptr.data, stor.size);
                    break :blk true;
                }
                break :blk false;
            } else blk: {
                // allocate the readback buffer
                readback.value_ptr.data = try common.allocator.alloc(u8, stor.size);
                break :blk true;
            };

            switch (stor.location) {
                .interface => |interface| { // `id` should be the last attachment index
                    switch (stage.stage) {
                        .gl_fragment, .vk_fragment => {
                            // append to debug draw buffers spec
                            {
                                var i: gl.@"enum" = 0;
                                while (i <= interface.location) : (i += 1) {
                                    draw_buffers[i] = @as(gl.@"enum", gl.COLOR_ATTACHMENT0) + i;
                                }
                                draw_buffers_len = @intCast(interface.location + 1);
                            }

                            if (create_storage) {
                                // Create a debug attachment for the framebuffer
                                {
                                    // SAFETY: assigned at the end of this block
                                    var new: gl.uint = undefined;
                                    gl.GenTextures(1, (&new)[0..1]);
                                    gl.BindTexture(gl.TEXTURE_2D, new);
                                    readback.value_ptr.ref = new; // cast to u64
                                    log.info("Created debug texture {d} for {} key {x}", .{ new, stage.ref, key });
                                }
                                const format = formatToPlatform(interface.format);
                                gl.TexImage2D(
                                    gl.TEXTURE_2D,
                                    0,
                                    format.internal_format,
                                    @intCast(p_state.params.context.screen[0]),
                                    @intCast(p_state.params.context.screen[1]),
                                    0,
                                    format.format,
                                    format.type,
                                    null,
                                );
                            }

                            // Attach the debug-output-channel textures to the current framebuffer (or create a new if there is none)
                            result.fbo = snapshot.fbo;
                            if (snapshot.fbo == 0) {
                                // default framebuffer does not support attachments so we must replace it with a custom one
                                if (result.fbo == 0) {
                                    gl.GenFramebuffers(1, (&result.fbo)[0..1]);
                                }
                                gl.BindFramebuffer(gl.FRAMEBUFFER, result.fbo);
                                log.debug("Created debug FBO {d}", .{result.fbo});
                                //create depth and stencil attachment
                                // SAFETY: assigned right after by OpenGL
                                var depth_stencil: gl.uint = undefined;
                                gl.GenRenderbuffers(1, (&depth_stencil)[0..1]);
                                gl.BindRenderbuffer(gl.RENDERBUFFER, depth_stencil);
                                gl.RenderbufferStorage(
                                    gl.RENDERBUFFER,
                                    gl.DEPTH24_STENCIL8,
                                    @intCast(p_state.params.context.screen[0]),
                                    @intCast(p_state.params.context.screen[1]),
                                );
                                gl.FramebufferRenderbuffer(gl.FRAMEBUFFER, gl.DEPTH_STENCIL_ATTACHMENT, gl.RENDERBUFFER, depth_stencil);
                                for (0..interface.location) |i| {
                                    // create all previous color attachments
                                    if (c_state.replacement_attachment_textures[i] == 0) { // TODO handle resolution change
                                        gl.GenTextures(1, @ptrCast(&c_state.replacement_attachment_textures[i]));
                                    }
                                    gl.BindTexture(gl.TEXTURE_2D, c_state.replacement_attachment_textures[i]); //TODO mimic original texture formats
                                    gl.TexImage2D(
                                        gl.TEXTURE_2D,
                                        0,
                                        gl.RGBA,
                                        @intCast(p_state.params.context.screen[0]),
                                        @intCast(p_state.params.context.screen[1]),
                                        0,
                                        gl.RGBA,
                                        gl.FLOAT,
                                        null,
                                    );
                                }
                            }
                            gl.FramebufferTexture(
                                gl.DRAW_FRAMEBUFFER,
                                gl.COLOR_ATTACHMENT0 + @as(gl.@"enum", @intCast(interface.location)),
                                @intCast(readback.value_ptr.ref),
                                0,
                            );
                        },
                        else => unreachable, //TODO transform feedback
                    }
                },
                .buffer => |buffer| {
                    if (create_storage) {
                        // SAFETY: assigned at the end of this block
                        var new: gl.uint = undefined;
                        gl.GenBuffers(1, (&new)[0..1]);
                        gl.BindBufferBase(gl.SHADER_STORAGE_BUFFER, @intCast(buffer.binding), new);
                        log.info("Created debug buffer {d} for {} key {x}", .{ new, stage.ref, key });
                        if (isProcLoaded("BufferStorage")) {
                            gl.BufferStorage(gl.SHADER_STORAGE_BUFFER, @intCast(readback.value_ptr.data.len), null, gl.CLIENT_STORAGE_BIT);
                        } else {
                            gl.BufferData(gl.SHADER_STORAGE_BUFFER, @intCast(readback.value_ptr.data.len), null, gl.STATIC_READ);
                        }
                        readback.value_ptr.ref = new; // cast to u64

                        if (common.logging.std_options.log_level == .debug) {
                            // SAFETY: assigned right below
                            var size: gl.int = undefined;
                            gl.GetBufferParameteriv(gl.SHADER_STORAGE_BUFFER, gl.BUFFER_SIZE, @ptrCast(&size));
                            log.debug("{d} size {d} bytes", .{ new, size });
                        }
                    }
                    if (stor.zero) {
                        clearReadbackBuffer(readback.value_ptr);
                    }
                },
            }
            // now the ref must totally not be undefined
            if (create_storage) {
                try c_state.readbacks_cache.put(common.allocator, readback.value_ptr.ref, key);
            }
            // it is ok to siletly ignore that nothing was removed because the ref is new
            _ = unused_readback_refs.swapRemove(readback.value_ptr.ref);
        }
    }
    for (current.instrument_clients.items) |*instr| {
        if (instr.onBeforeDraw) |onBeforeDraw| {
            const r = onBeforeDraw(current.toOpaque(), instrumentation);
            if (r != 0) {
                log.err("Instrumentation backend onBeforeDraw failed with result {d} at {?}", .{ r, @errorReturnTrace() });
            }
        }
    }
    p_state.uniforms_dirty = false;

    // Purge unused readback buffers
    for (unused_readback_refs.keys()) |r| {
        const k = c_state.readbacks_cache.fetchSwapRemove(r).?;
        std.debug.assert(c_state.readbacks.swapRemove(k.value));
    }
    // Apply the new drawBuffers spec
    if (draw_buffers_len > snapshot.draw_buffers_len) {
        gl.DrawBuffers(@as(gl.sizei, @intCast(draw_buffers_len)), &draw_buffers);
    }
    return result;
}

fn clearReadbackBuffer(readback: *const decls.instrumentation.Readback) void {
    gl.BindBuffer(gl.COPY_WRITE_BUFFER, @intCast(readback.ref));
    if (isProcLoaded("ClearBufferData")) {
        var zero: u32 = 0;
        // This should exist in same circumstances as gl.BufferStorage that was used to create it
        gl.ClearBufferData(gl.COPY_WRITE_BUFFER, gl.R32UI, gl.RED_INTEGER, gl.UNSIGNED_INT, &zero);
    } else {
        // TODO more efficient zeroing? if exists...
        @memset(readback.data, 0);
        gl.BufferData(gl.COPY_WRITE_BUFFER, @intCast(readback.data.len), readback.data.ptr, gl.STATIC_READ);
    }
}

/// Impement glReadnPixels for contexts older than Gl 4.5 and set pixel pack parameters to defaults
fn readPixels(options: struct {
    x: gl.int,
    y: gl.int,
    width: gl.sizei,
    height: gl.sizei,
    format: gl.@"enum",
    type: gl.@"enum",
    buf_size: usize,
    pixels: [*]u8,
}) std.mem.Allocator.Error!void {
    // Reset pixel pack parameters
    gl.BindBuffer(gl.PIXEL_PACK_BUFFER, 0); // we do not want any PIXEL_PACK_BUFFER to be bound

    gl.PixelStorei(gl.PACK_SWAP_BYTES, 0);
    gl.PixelStorei(gl.PACK_LSB_FIRST, 0);
    gl.PixelStorei(gl.PACK_ROW_LENGTH, 0);
    gl.PixelStorei(gl.PACK_SKIP_ROWS, 0);
    gl.PixelStorei(gl.PACK_SKIP_PIXELS, 0);
    gl.PixelStorei(gl.PACK_SKIP_IMAGES, 0);
    gl.PixelStorei(gl.PACK_ALIGNMENT, 1);

    if (isProcLoaded("ReadnPixels")) {
        gl.ReadnPixels(options.x, options.y, options.width, options.height, options.format, options.type, @intCast(options.buf_size), options.pixels);
    } else {
        const pixels_size: usize = @intCast((options.width - options.x) * (options.height - options.y));
        if (pixels_size > options.buf_size) {
            log.warn(
                "glReadnPixels is not supported, falling back to glReadPixels. Source size is {d}, buffer size is {d}",
                .{ pixels_size, options.buf_size },
            );
            const temp = try common.allocator.alloc(u8, pixels_size);
            defer common.allocator.free(temp);
            gl.ReadPixels(options.x, options.y, options.width, options.height, options.format, options.type, temp.ptr);
            @memcpy(options.pixels, temp[0..options.buf_size]);
            // TODO do not use memcpy but instead move or realloc or resize
        } else {
            gl.ReadPixels(options.x, options.y, options.width, options.height, options.format, options.type, options.pixels);
        }
    }
}

fn processOutput(instrumentation: decls.instrumentation.Result, platform: decls.instrumentation.PlatformParamsGL) !void {
    const c_state = state.getPtr(current.context).?;
    gl.MemoryBarrier(gl.BUFFER_UPDATE_BARRIER_BIT | gl.FRAMEBUFFER_BARRIER_BIT);

    const program = frontend.Shader.Program.fromOpaque(instrumentation.program);

    for (program.stages.values()) |stage| {
        const st = stage.state orelse continue;
        for (st.channels.out.keys(), st.channels.out.values()) |key, stor| {
            try c_state.hydrateReadback(key, stor, stage);
        }
    }
    for (current.instrument_clients.items) |*instrument| {
        if (instrument.onResult) |onResult| {
            const r = onResult(current.toOpaque(), instrumentation, @ptrCast(&c_state.readbacks), platform.toOpaque());

            if (r != 0) {
                log.err("Instrumentation client onResult failed with result {d} at {?}", .{ r, @errorReturnTrace() });
            }
        }
    }
}

//#endregion

//
//#region State queries
//
const GeneralParams = struct {
    used_buffers: std.ArrayListUnmanaged(usize),
};
fn getGeneralParams(program_ref: gl.uint) !GeneralParams {
    // used bindings
    var used_buffers = std.ArrayListUnmanaged(usize).empty;
    // used indexes
    // SAFETY: assigned right after by OpenGL
    var used_buffers_count: gl.int = undefined;
    gl.GetProgramInterfaceiv(program_ref, gl.SHADER_STORAGE_BLOCK, gl.ACTIVE_RESOURCES, @ptrCast(&used_buffers_count));
    var i: gl.int = 0;
    while (i < used_buffers_count) : (i += 1) { // for each buffer index
        const param: gl.@"enum" = gl.BUFFER_BINDING;
        // SAFETY: assigned right after by OpenGL
        var binding: gl.uint = undefined; // get the binding number
        gl.GetProgramResourceiv(program_ref, gl.SHADER_STORAGE_BLOCK, @intCast(i), 1, @ptrCast(&param), 1, null, @ptrCast(&binding));
        // Get the buffer object bound to that point
        // SAFETY: assigned right after by OpenGL
        var buffer: gl.int = undefined;
        gl.GetIntegeri_v(gl.SHADER_STORAGE_BUFFER_BINDING, binding, @ptrCast(&buffer));

        const c_state = state.get(current.context).?;
        if (buffer < 0 or !c_state.readbacks_cache.contains(@intCast(buffer))) {
            try used_buffers.append(common.allocator, binding);
        }
    }

    return GeneralParams{ .used_buffers = used_buffers };
}

fn getFrambufferSize(fbo: gl.uint) [2]gl.int {
    if (fbo == 0) {
        var viewport: [4]gl.int = undefined;
        gl.GetIntegerv(gl.VIEWPORT, &viewport);
        return .{ viewport[2], viewport[3] };
    }
    var attachment_object_name: gl.uint = 0;
    gl.GetFramebufferAttachmentParameteriv(
        gl.FRAMEBUFFER,
        gl.COLOR_ATTACHMENT0,
        gl.FRAMEBUFFER_ATTACHMENT_OBJECT_NAME,
        @ptrCast(&attachment_object_name),
    );

    var attachment_object_type: gl.int = 0;
    gl.GetFramebufferAttachmentParameteriv(
        gl.FRAMEBUFFER,
        gl.COLOR_ATTACHMENT0,
        gl.FRAMEBUFFER_ATTACHMENT_OBJECT_TYPE,
        @ptrCast(&attachment_object_type),
    );

    var result = [_]gl.int{ 0, 0 };
    if (attachment_object_type == gl.TEXTURE) {
        gl.GetTextureLevelParameteriv(attachment_object_name, 0, gl.TEXTURE_WIDTH, @ptrCast(&result[0]));
        gl.GetTextureLevelParameteriv(gl.TEXTURE_2D, 0, gl.TEXTURE_HEIGHT, @ptrCast(&result[1]));
    } else if (attachment_object_type == gl.RENDERBUFFER) {
        gl.BindRenderbuffer(gl.RENDERBUFFER, attachment_object_name);
        gl.GetRenderbufferParameteriv(gl.RENDERBUFFER, gl.RENDERBUFFER_WIDTH, @ptrCast(&result[0]));
        gl.GetRenderbufferParameteriv(gl.RENDERBUFFER, gl.RENDERBUFFER_HEIGHT, @ptrCast(&result[1]));
    }
    return result;
}

fn getContextParams(program: *frontend.Shader.Program) !frontend.Shader.Program.State.Params.Context {
    const c_state = state.getPtr(current.context) orelse return error.NoState;

    // Check if transform feedback is active -> no fragment shader will be executed
    // SAFETY: assigned right after by OpenGL
    var some_feedback_buffer: gl.int = undefined;
    gl.GetIntegerv(gl.TRANSFORM_FEEDBACK_BUFFER_BINDING, @ptrCast(&some_feedback_buffer));
    // TODO or check indexed_buffer_bindings[BufferType.TransformFeedback] != 0 ?

    // Can be u5 because maximum attachments is limited to 32 by the API, and is often limited to 8
    // TODO query GL_PROGRAM_OUTPUT to check actual used attachments
    var used_attachments: std.ArrayList(u5) = .empty;
    try used_attachments.ensureTotalCapacity(common.allocator, @intCast(c_state.max.attachments));
    defer used_attachments.deinit(common.allocator);

    // NOTE we assume that all attachments that shader really uses are bound
    // SAFETY: assigned right after by OpenGL
    var current_fbo: gl.uint = undefined;
    gl.GetIntegerv(gl.FRAMEBUFFER_BINDING, @ptrCast(&current_fbo));

    // Get screen size
    const screen = if (some_feedback_buffer == 0) getFrambufferSize(current_fbo) else [_]gl.int{ 0, 0 };
    const general_params = try getGeneralParams(program.ref.cast(gl.uint));
    const used_interface = try Snapshot.getOutputInterface(program.ref.cast(gl.uint));
    const screen_u = [_]usize{ @intCast(screen[0]), @intCast(screen[1]) };

    var buffer_mode: gl.int = 0;
    gl.GetProgramiv(program.ref.cast(gl.uint), gl.TRANSFORM_FEEDBACK_BUFFER_MODE, @ptrCast(&buffer_mode));
    return frontend.Shader.Program.State.Params.Context{
        .max_attachments = c_state.max.attachments,
        .max_buffers = @intCast(c_state.max.buffers),
        .max_xfb = if (buffer_mode == gl.SEPARATE_ATTRIBS)
            @max(0, c_state.max.xfb.streams * c_state.max.xfb.sep_components)
        else
            @max(0, c_state.max.xfb.interleaved_components),
        .search_paths = c_state.search_paths,
        .screen = screen_u,
        .used_buffers = general_params.used_buffers,
        .used_interface = used_interface,
    };
}

/// Queues an event to be send to the Command System. The drawing will be paused after the event is sent.
pub fn eventBreak(event: commands.Event) !void {
    const c_state = state.getPtr(current.context).?;
    return c_state.eventBreak(event);
}

fn beginQueries() void {
    const c_state = state.getPtr(current.context).?;

    gl.BeginQuery(gl.PRIMITIVES_GENERATED, c_state.queries.primitives);
    gl.BeginQuery(gl.SAMPLES_PASSED, c_state.queries.samples);
    gl.BeginQuery(gl.TIME_ELAPSED, c_state.queries.time);

    const xfb = &c_state.queries_xfb;
    // TODO handle stale queries from previous frame
    for (0..@intCast(c_state.max.xfb.buffers)) |i| {
        var xfb_stream: gl.int = 0;
        // check if some buffer is bound to the stream `i`
        gl.GetIntegeri_v(gl.TRANSFORM_FEEDBACK_BUFFER_BINDING, @intCast(i), (&xfb_stream)[0..1]);
        if (xfb_stream != 0) {
            xfb.ensureTotalCapacity(common.allocator, i) catch |err| {
                log.err("Failed to allocate memory for xfb queries: {}", .{err});
                return;
            };
            const len = xfb.items.len;
            const none = std.math.maxInt(gl.uint);
            if (len <= i) {
                xfb.expandToCapacity();
                for (len..i) |q| {
                    xfb.items[q] = none;
                }
            }
            if (xfb.items[i] == none) {
                gl.GenQueries(1, (&xfb.items[i])[0..1]);
            }
            gl.BeginQueryIndexed(gl.TRANSFORM_FEEDBACK_PRIMITIVES_WRITTEN, @intCast(i), xfb.items[i]);
        }
    }
}

fn endQueries() void {
    const c_state = state.getPtr(current.context).?;

    gl.EndQuery(gl.PRIMITIVES_GENERATED);
    gl.EndQuery(gl.SAMPLES_PASSED);
    gl.EndQuery(gl.TIME_ELAPSED);

    const xfb = &c_state.queries_xfb;
    for (xfb.items, 0..) |q, i| { // TODO streams vs buffers
        if (q != std.math.maxInt(gl.uint)) {
            gl.EndQueryIndexed(gl.TRANSFORM_FEEDBACK_PRIMITIVES_WRITTEN, @intCast(i));
        }
    }
}
//#endregion

//
//#region Drawing functions
//

/// Converts an optional pointer argument into the integer representation used
/// by the generated OpenGL bindings.
inline fn glPtr(p: anytype) usize {
    return switch (@typeInfo(@TypeOf(p))) {
        .optional => if (p) |ptr| @intFromPtr(ptr) else 0,
        .pointer => @intFromPtr(p),
        else => @intCast(p),
    };
}

fn FirstOrEmptyTuple(comptime T: type) type {
    const fields = @typeInfo(T).@"struct";
    if (fields.field_types.len == 0) return @TypeOf(.{});
    return @Tuple(&.{fields.field_types[0]});
}

fn firstOrEmpty(t: anytype) FirstOrEmptyTuple(@TypeOf(t)) {
    return if (@typeInfo(@TypeOf(t)).@"struct".field_types.len > 0)
        .{t[0]}
    else
        .{};
}

/// Returns true if the frame should be debugged
fn beginFrame() bool {
    waiterServe();

    current.events.processQueueNoThrow();
    return current.checkDebuggingOrRevert();
}

inline fn endFrame() void {
    // no-op when no frame tracking is compiled in
}

pub fn waiterServe() void {
    // Bring back the stolen context
    // TODO: what if the context was stolen from different than the main drawing thread
    const c_state = state.getPtr(current.context).?;

    switch (c_state.gl) {
        inline else => |params, backend| {
            const gl_backend = @field(loaders.APIs.gl, @tagName(backend));
            if (gl_backend.get_current) |get_current| {
                var prev_context: ?*const anyopaque = null;
                var context_released = false;
                while (waiter.requests(common.io)) |req| {
                    switch (req) {
                        .BorrowContext => {
                            if (!context_released) {
                                prev_context = get_current();
                                context_released = true;
                                _ = callRestNull(gl_backend.make_current[0], firstOrEmpty(params));
                            }
                            waiter.respondWaitEaten(common.io, .ContextFree);
                        },
                    }
                }

                if (context_released) {
                    _ = callConcatArgs(gl_backend.make_current[0], params, .{prev_context});
                }
            }
        },
    }
}

pub export fn glDispatchComputeGroupSizeARB(
    num_groups_x: gl.uint,
    num_groups_y: gl.uint,
    num_groups_z: gl.uint,
    group_size_x: gl.uint,
    group_size_y: gl.uint,
    group_size_z: gl.uint,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    defer endFrame();
    if (beginFrame()) {
        dispatchDebugCompute(
            instrumentCompute,
            .{[_]usize{
                @intCast(num_groups_x), @intCast(num_groups_y), @intCast(num_groups_z),
                @intCast(group_size_x), @intCast(group_size_y), @intCast(group_size_z),
            }},
            gl.DispatchComputeGroupSizeARB,
            .{
                num_groups_x, num_groups_y, num_groups_z,
                group_size_x, group_size_y, group_size_z,
            },
        );
    } else gl.DispatchComputeGroupSizeARB(num_groups_x, num_groups_y, num_groups_z, group_size_x, group_size_y, group_size_z);
}

pub export fn glDispatchCompute(num_groups_x: gl.uint, num_groups_y: gl.uint, num_groups_z: gl.uint) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    defer endFrame();
    if (beginFrame()) {
        const group_sizes = Snapshot.getGroupSizes();
        dispatchDebugCompute(
            instrumentCompute,
            .{[_]usize{
                @intCast(num_groups_x),   @intCast(num_groups_y),   @intCast(num_groups_z),
                @intCast(group_sizes[0]), @intCast(group_sizes[1]), @intCast(group_sizes[2]),
            }},
            gl.DispatchCompute,
            .{ num_groups_x, num_groups_y, num_groups_z },
        );
    } else gl.DispatchCompute(num_groups_x, num_groups_y, num_groups_z);
}

const IndirectComputeCommand = extern struct {
    num_groups_x: gl.uint,
    num_groups_y: gl.uint,
    num_groups_z: gl.uint,
};
pub export fn glDispatchComputeIndirect(address: gl.intptr) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    defer endFrame();
    if (beginFrame()) {
        var command = IndirectComputeCommand{ .num_groups_x = 1, .num_groups_y = 1, .num_groups_z = 1 };
        //check GL_DISPATCH_INDIRECT_BUFFER
        var buffer: gl.int = 0;
        gl.GetIntegerv(gl.DISPATCH_INDIRECT_BUFFER_BINDING, @ptrCast(&buffer));
        if (buffer != 0) {
            gl.GetBufferSubData(gl.DISPATCH_INDIRECT_BUFFER, address, @sizeOf(IndirectComputeCommand), &command);
        }
        const group_sizes = Snapshot.getGroupSizes();

        dispatchDebugCompute(instrumentCompute, .{[_]usize{
            @intCast(command.num_groups_x),
            @intCast(command.num_groups_y),
            @intCast(command.num_groups_z),
            @intCast(group_sizes[0]),
            @intCast(group_sizes[1]),
            @intCast(group_sizes[2]),
        }}, gl.DispatchComputeIndirect, .{address});
    } else gl.DispatchComputeIndirect(address);
}

pub export fn glDrawArrays(mode: gl.@"enum", first: gl.int, count: gl.sizei) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    defer endFrame();
    if (beginFrame()) {
        dispatchDebugDraw(instrumentDraw, .{ count, 1 }, gl.DrawArrays, .{ mode, first, count });
    } else gl.DrawArrays(mode, first, count);
}

pub export fn glDrawArraysInstanced(mode: gl.@"enum", first: gl.int, count: gl.sizei, instanceCount: gl.sizei) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    defer endFrame();
    if (beginFrame()) {
        dispatchDebugDraw(instrumentDraw, .{ count, instanceCount }, gl.DrawArraysInstanced, .{ mode, first, count, instanceCount });
    } else gl.DrawArraysInstanced(mode, first, count, instanceCount);
}

pub export fn glDrawElements(mode: gl.@"enum", count: gl.sizei, _type: gl.@"enum", indices: usize) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    defer endFrame();
    if (beginFrame()) {
        dispatchDebugDraw(instrumentDraw, .{ count, 1 }, gl.DrawElements, .{ mode, count, _type, glPtr(indices) });
    } else gl.DrawElements(mode, count, _type, indices);
}

pub export fn glDrawElementsInstanced(
    mode: gl.@"enum",
    count: gl.sizei,
    _type: gl.@"enum",
    indices: ?*const anyopaque,
    instanceCount: gl.sizei,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    defer endFrame();
    if (beginFrame()) {
        dispatchDebugDraw(
            instrumentDraw,
            .{ count, instanceCount },
            gl.DrawElementsInstanced,
            .{ mode, count, _type, glPtr(indices), instanceCount },
        );
    } else gl.DrawElementsInstanced(mode, count, _type, glPtr(indices), instanceCount);
}

pub export fn glDrawElementsBaseVertex(
    mode: gl.@"enum",
    count: gl.sizei,
    _type: gl.@"enum",
    indices: ?*const anyopaque,
    basevertex: gl.int,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    defer endFrame();
    if (beginFrame()) {
        dispatchDebugDraw(instrumentDraw, .{ count, 1 }, gl.DrawElementsBaseVertex, .{ mode, count, _type, glPtr(indices), basevertex });
    } else gl.DrawElementsBaseVertex(mode, count, _type, glPtr(indices), basevertex);
}

pub export fn glDrawElementsInstancedBaseVertex(
    mode: gl.@"enum",
    count: gl.sizei,
    _type: gl.@"enum",
    indices: ?*const anyopaque,
    instanceCount: gl.sizei,
    basevertex: gl.int,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    defer endFrame();
    if (beginFrame()) {
        dispatchDebugDraw(
            instrumentDraw,
            .{ count, instanceCount },
            gl.DrawElementsInstancedBaseVertex,
            .{ mode, count, _type, glPtr(indices), instanceCount, basevertex },
        );
    } else gl.DrawElementsInstancedBaseVertex(mode, count, _type, glPtr(indices), instanceCount, basevertex);
}

pub export fn glDrawRangeElements(
    mode: gl.@"enum",
    start: gl.uint,
    end: gl.uint,
    count: gl.sizei,
    _type: gl.@"enum",
    indices: ?*const anyopaque,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    defer endFrame();
    if (beginFrame()) {
        dispatchDebugDraw(instrumentDraw, .{ count, 1 }, gl.DrawRangeElements, .{ mode, start, end, count, _type, glPtr(indices) });
    } else gl.DrawRangeElements(mode, start, end, count, _type, glPtr(indices));
}

pub export fn glDrawRangeElementsBaseVertex(
    mode: gl.@"enum",
    start: gl.uint,
    end: gl.uint,
    count: gl.sizei,
    _type: gl.@"enum",
    indices: ?*const anyopaque,
    basevertex: gl.int,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    defer endFrame();
    if (beginFrame()) {
        dispatchDebugDraw(
            instrumentDraw,
            .{ count, 1 },
            gl.DrawRangeElementsBaseVertex,
            .{ mode, start, end, count, _type, glPtr(indices), basevertex },
        );
    } else gl.DrawRangeElementsBaseVertex(mode, start, end, count, _type, glPtr(indices), basevertex);
}

pub export fn glDrawElementsInstancedBaseVertexBaseInstance(
    mode: gl.@"enum",
    count: gl.sizei,
    _type: gl.@"enum",
    indices: ?*const anyopaque,
    instanceCount: gl.sizei,
    basevertex: gl.int,
    baseInstance: gl.uint,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    defer endFrame();
    if (beginFrame()) {
        dispatchDebugDraw(
            instrumentDraw,
            .{ count, instanceCount },
            gl.DrawElementsInstancedBaseVertexBaseInstance,
            .{ mode, count, _type, glPtr(indices), instanceCount, basevertex, baseInstance },
        );
    } else gl.DrawElementsInstancedBaseVertexBaseInstance(mode, count, _type, glPtr(indices), instanceCount, basevertex, baseInstance);
}

pub export fn glDrawElementsInstancedBaseInstance(
    mode: gl.@"enum",
    count: gl.sizei,
    _type: gl.@"enum",
    indices: ?*const anyopaque,
    instanceCount: gl.sizei,
    baseInstance: gl.uint,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    defer endFrame();
    if (beginFrame()) {
        dispatchDebugDraw(
            instrumentDraw,
            .{ count, instanceCount },
            gl.DrawElementsInstancedBaseInstance,
            .{ mode, count, _type, glPtr(indices), instanceCount, baseInstance },
        );
    } else gl.DrawElementsInstancedBaseInstance(mode, count, _type, glPtr(indices), instanceCount, baseInstance);
}

const IndirectCommand = extern struct {
    count: gl.uint, //again opengl mismatch GLuint vs GLint
    instanceCount: gl.uint,
    first: gl.uint,
    baseInstance: gl.uint,
};
pub fn parseIndirect(indirect: ?*const IndirectCommand) IndirectCommand {
    // check if GL_DRAW_INDIRECT_BUFFER is bound
    var buffer: gl.uint = 0;
    gl.GetIntegerv(gl.DRAW_INDIRECT_BUFFER_BINDING, @ptrCast(&buffer));
    if (buffer != 0) {
        // get the data from the buffer
        // SAFETY: assigned right after by OpenGL
        var data: IndirectCommand = undefined;
        gl.GetBufferSubData(gl.DRAW_INDIRECT_BUFFER, @intCast(@intFromPtr(indirect)), @intCast(@sizeOf(IndirectCommand)), &data);

        return data;
    }

    return if (indirect) |i| i.* else IndirectCommand{ .count = 0, .instanceCount = 1, .first = 0, .baseInstance = 0 };
}

pub export fn glDrawArraysIndirect(mode: gl.@"enum", indirect: ?*const IndirectCommand) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    defer endFrame();
    if (beginFrame()) {
        const i = parseIndirect(indirect);
        dispatchDebugDraw(
            instrumentDraw,
            .{ @as(gl.sizei, @intCast(i.count)), @as(gl.sizei, @intCast(i.instanceCount)) },
            gl.DrawArraysIndirect,
            .{ mode, glPtr(indirect) },
        );
    } else gl.DrawArraysIndirect(mode, glPtr(indirect));
}

pub export fn glDrawElementsIndirect(mode: gl.@"enum", _type: gl.@"enum", indirect: ?*const IndirectCommand) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    defer endFrame();
    if (beginFrame()) {
        const i = parseIndirect(indirect);
        dispatchDebugDraw(
            instrumentDraw,
            .{ @as(gl.sizei, @intCast(i.count)), @as(gl.sizei, @intCast(i.instanceCount)) },
            gl.DrawElementsIndirect,
            .{ mode, _type, glPtr(indirect) },
        );
    } else gl.DrawElementsIndirect(mode, _type, glPtr(indirect));
}

pub export fn glDrawArraysInstancedBaseInstance(
    mode: gl.@"enum",
    first: gl.int,
    count: gl.sizei,
    instanceCount: gl.sizei,
    baseInstance: gl.uint,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    defer endFrame();
    if (beginFrame()) {
        dispatchDebugDraw(
            instrumentDraw,
            .{ count, instanceCount },
            gl.DrawArraysInstancedBaseInstance,
            .{ mode, first, count, instanceCount, baseInstance },
        );
    } else gl.DrawArraysInstancedBaseInstance(mode, first, count, instanceCount, baseInstance);
}

pub export fn glDrawTransformFeedback(mode: gl.@"enum", id: gl.uint) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    defer endFrame();
    if (beginFrame()) {
        const query = state.getPtr(current.context).?.queries_xfb.items[0];
        // get GL_TRANSFORM_FEEDBACK_PRIMITIVES_WRITTEN
        // SAFETY: assigned right after by OpenGL
        var primitiveCount: gl.int = undefined;
        gl.GetQueryObjectiv(query, gl.QUERY_RESULT, @ptrCast(&primitiveCount));
        dispatchDebugDraw(instrumentDraw, .{ primitiveCount, 1 }, gl.DrawTransformFeedback, .{ mode, id });
    } else gl.DrawTransformFeedback(mode, id);
}

pub export fn glDrawTransformFeedbackInstanced(mode: gl.@"enum", id: gl.uint, instanceCount: gl.sizei) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    defer endFrame();
    if (beginFrame()) {
        const query = state.getPtr(current.context).?.queries_xfb.items[0];
        // get GL_TRANSFORM_FEEDBACK_PRIMITIVES_WRITTEN
        // SAFETY: assigned right after by OpenGL
        var primitiveCount: gl.int = undefined;
        gl.GetQueryObjectiv(query, gl.QUERY_RESULT, @ptrCast(&primitiveCount));
        dispatchDebugDraw(instrumentDraw, .{ primitiveCount, instanceCount }, gl.DrawTransformFeedbackInstanced, .{ mode, id, instanceCount });
    } else gl.DrawTransformFeedbackInstanced(mode, id, instanceCount);
}

pub export fn glDrawTransformFeedbackStream(mode: gl.@"enum", id: gl.uint, stream: gl.uint) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    defer endFrame();
    if (beginFrame()) {
        const query = state.getPtr(current.context).?.queries_xfb.items[stream];
        // get GL_TRANSFORM_FEEDBACK_PRIMITIVES_WRITTEN
        // SAFETY: assigned right after by OpenGL
        var primitiveCount: gl.int = undefined;
        gl.GetQueryObjectiv(query, gl.QUERY_RESULT, @ptrCast(&primitiveCount));
        dispatchDebugDraw(instrumentDraw, .{ primitiveCount, 1 }, gl.DrawTransformFeedbackStream, .{ mode, id, stream });
    } else gl.DrawTransformFeedbackStream(mode, id, stream);
}

pub export fn glDrawTransformFeedbackStreamInstanced(mode: gl.@"enum", id: gl.uint, stream: gl.uint, instanceCount: gl.sizei) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    defer endFrame();
    if (beginFrame()) {
        const query = state.getPtr(current.context).?.queries_xfb.items[stream];
        // get GL_TRANSFORM_FEEDBACK_PRIMITIVES_WRITTEN
        // SAFETY: assigned right after by OpenGL
        var primitiveCount: gl.int = undefined;
        gl.GetQueryObjectiv(query, gl.QUERY_RESULT, @ptrCast(&primitiveCount));
        dispatchDebugDraw(
            instrumentDraw,
            .{ primitiveCount, instanceCount },
            gl.DrawTransformFeedbackStreamInstanced,
            .{ mode, id, stream, instanceCount },
        );
    } else gl.DrawTransformFeedbackStreamInstanced(mode, id, stream, instanceCount);
}
//#endregion

//
//#region Interface
//
/// Maximum number of lines from the shader source to scan for deshader pragmas
/// Supports pragmas:
/// ```glsl
/// #pragma deshader [property] "[value1]" "[value2]"
/// #pragma deshader breakpoint
/// #pragma deshader breakpoint-if [expression]
/// #pragma deshader breakpoint-after [expression]
/// #pragma deshader print "format string" [value1] [value2] ...
/// #pragma deshader print-if [expression] "format string" [value1] [value2] ...
/// #pragma deshader source "path/to/virtual/or/workspace/relative/file.glsl"
/// #pragma deshader source-link "path/to/etc/file.glsl" // - link to previous source
/// #pragma deshader source-purge-previous "path/to/etc/file.glsl" // - purge previous source (if exists)
/// #pragma deshader workspace "/another/real/path" "/virtual/path" // - include real path in vitual workspace (for the current context)
/// #pragma deshader workspace-overwrite "/absolute/real/path" "/virtual/path" // - purge all previous virtual paths and include real path
/// // in vitual workspace
/// ```
/// Does not support multiline pragmas with \ at the end of line
// TODO mutliple shaders for the same stage (OpenGL treats them as if concatenated)
pub export fn glShaderSource(shader: gl.uint, count: gl.sizei, sources: [*][*:0]const gl.char, lengths: ?[*]gl.int) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    std.debug.assert(count != 0);
    const single_chunk = commands.setting_vars.singleChunkShader;

    // convert from gl.int to usize array
    const wide_count: usize = @intCast(count);
    var lengths_wide: ?[*]usize = if (lengths != null or single_chunk) (common.allocator.alloc(usize, wide_count) catch |err| {
        log.err("Failed to allocate memory for shader sources lengths: {any}", .{err});
        return;
    }).ptr else null;
    // SAFETY: used only if `single_chunk` is true
    var total_length: usize = if (single_chunk) 0 else undefined;

    // SAFETY: used only if `single_chunk` is true
    var merged: [:0]u8 = undefined;
    defer if (single_chunk) common.allocator.free(merged);

    if (lengths != null) {
        for (lengths.?[0..wide_count], lengths_wide.?[0..wide_count]) |len, *target| {
            target.* = @intCast(len);
            if (single_chunk) {
                total_length += target.*;
            }
        }
    }
    if (single_chunk) {
        if (lengths == null) {
            for (sources[0..wide_count], lengths_wide.?) |s, *l| {
                const len = std.mem.len(s);
                l.* = len;
                total_length += len;
            }
        }
        merged = common.allocator.allocSentinel(u8, total_length, 0) catch |err| {
            log.err("Failed to allocate memory for shader sources lengths: {any}", .{err});
            return;
        };

        var offset: usize = 0;
        for (sources[0..wide_count], 0..) |s, i| {
            const len = lengths_wide.?[i];
            @memcpy(merged[offset .. offset + len], s[0..len]);
            offset += len;
        }
    }
    defer if (lengths_wide) |l| common.allocator.free(l[0..wide_count]);

    const shader_wide: usize = @intCast(shader);
    // Create untagged shader source
    current.stageSource(decls.shaders.StagePayload{
        .ref = shader_wide,
        .count = if (single_chunk) 1 else wide_count,
        .sources = if (single_chunk) (&[_]CString{merged.ptr}).ptr else sources,
        .lengths = if (single_chunk) (&[_]usize{total_length}).ptr else lengths_wide,
        .language = decls.shaders.LanguageType.GLSL,
    }, true) catch |err| {
        log.warn("Failed to add shader source {x} cache: {any}", .{ shader, err });
    };
    gl.ShaderSource(shader, count, sources, lengths);
}

/// Convenience function for wrapping function calls, catching errors and logging them
fn wrapErrorHandling(comptime function: anytype, _args: anytype) void {
    @call(.auto, function, _args) catch |err| {
        log.err("Error in {s}({}): {} {?}", .{ @typeName(@TypeOf(function)), _args, err, @errorReturnTrace() });
    };
}

fn defaultCompileShader(s: *decls.types.Service, source: decls.shaders.StagePayload, instrumented: CString, length: i32) callconv(.c) u8 {
    const service = frontend.fromOpaque(s);
    if (current != service and waiter.request(common.io, .BorrowContext) != .ContextFree) {
        log.err("Could not request borrowing context from the drawing thead.", .{});
        return 3;
    }

    const c_state = state.getPtr(service.context) orelse return 3;
    const prev_context = switchContext(c_state.gl, service.context);
    defer {
        setContext(c_state.gl, prev_context);
        waiter.eatingDone(common.io);
    }

    const shader: gl.uint = @intCast(source.ref);
    if (length > 0) {
        gl.ShaderSource(shader, 1, @ptrCast(&instrumented), @ptrCast(&length));
    } else {
        const lengths_i32 = if (source.lengths) |lengths| blk: {
            var result = common.allocator.alloc(i32, @intCast(source.count)) catch |err| {
                log.err("Failed to allocate memory for shader sources lengths: {any}", .{err});
                return 1;
            };
            for (lengths[0..source.count], result[0..source.count]) |len, *target| {
                target.* = @intCast(len);
            }
            break :blk result;
        } else null;
        defer if (lengths_i32) |l| common.allocator.free(l);
        gl.ShaderSource(shader, @intCast(source.count), source.sources orelse {
            log.err("No sources provided for {}", .{shader});
            return 1;
        }, if (lengths_i32) |l| l.ptr else null);
    }
    gl.CompileShader(shader);

    // SAFETY: assigned right after by OpenGL
    var info_length: gl.sizei = undefined;
    gl.GetShaderiv(shader, gl.INFO_LOG_LENGTH, @ptrCast(&info_length));
    if (info_length > 0) {
        const info_log: [*:0]gl.char = common.allocator.allocSentinel(gl.char, @intCast(info_length - 1), 0) catch |err| {
            log.err("Failed to allocate memory for shader info log: {any}", .{err});
            return 1;
        };
        defer common.allocator.free(info_log[0..@intCast(info_length)]);
        gl.GetShaderInfoLog(shader, info_length, null, info_log);
        var paths: ?String = null;
        if (source.count > 0 and source.paths != null) {
            if (common.joinInnerZ(common.allocator, "; ", source.paths.?[0..source.count])) |joined| {
                paths = joined;
            } else |err| {
                log.warn("Failed to join shader paths: {any}", .{err});
            }
        }
        log.info("{} at path '{?s}' info:\n{s}", .{ source.ref, paths, info_log });
        if (paths) |p| {
            common.allocator.free(p);
        }
        if (length > 0) {
            log.debug("{} instrumented source: {s}", .{ source.ref, instrumented[0..@intCast(length)] });
        }
        for (0..source.count) |i| {
            const part = source.sources.?[i];
            log.debug("{} original source {d}: {s}", .{ source.ref, i, part[0..if (source.lengths) |l| l[i] else std.mem.len(part)] });
        }

        // SAFETY: assigned right after by OpenGL
        var success: gl.int = undefined;
        gl.GetShaderiv(shader, gl.COMPILE_STATUS, @ptrCast(&success));
        if (success == 0) {
            log.err("{} compilation failed", .{source.ref});
            return 1;
        }
    }
    return 0;
}

fn defaultGetCurrentSource(s: *decls.types.Service, _: ?*anyopaque, ref: u64, _: ?CString, _: usize) callconv(.c) ?CString {
    const service = frontend.fromOpaque(s);
    const c_state = state.getPtr(service.context) orelse return null;

    if (current != service and waiter.request(common.io, .BorrowContext) != .ContextFree) {
        log.err("Could not request borrowing context from the drawing thead.", .{});
        return null;
    }
    const prev_context = switchContext(c_state.gl, service.context);
    defer {
        setContext(c_state.gl, prev_context);
        waiter.eatingDone(common.io);
    }

    const shader: gl.uint = @intCast(ref);

    // SAFETY: assigned right after by OpenGL
    var length: gl.sizei = undefined;
    // TODO bind the correct context
    gl.GetShaderiv(shader, gl.SHADER_SOURCE_LENGTH, @ptrCast(&length));
    if (length == 0) {
        log.err("{} has no source", .{shader});
        return null;
    }
    const source: [*:0]gl.char = common.allocator.allocSentinel(gl.char, @intCast(length - 1), 0) catch |err| {
        log.err("Failed to allocate memory for shader source: {any}", .{err});
        return null;
    };
    gl.GetShaderSource(shader, length, &length, source);

    return source;
}

/// If count is 0, the function will only link the program. Otherwise it will attach the shaders in the order they are stored in the payload.
fn defaultLink(s: *decls.types.Service, self: decls.shaders.ProgramPayload) callconv(.c) u8 {
    const service = frontend.fromOpaque(s);
    const c_state = state.getPtr(service.context) orelse return 3;

    if (current != service and waiter.request(common.io, .BorrowContext) != .ContextFree) {
        log.err("Could not request borrowing context from the drawing thead.", .{});
        return 3;
    }
    const prev_context = switchContext(c_state.gl, service.context);
    defer {
        setContext(c_state.gl, prev_context);
        waiter.eatingDone(common.io);
    }

    const program: gl.uint = @intCast(self.ref);
    var i: usize = 0;
    while (i < self.count) : (i += 1) {
        gl.AttachShader(program, @intCast(self.shaders.?[i]));
        if (gl.GetError() != gl.NO_ERROR) {
            log.err("Failed to attach {} to program {d}", .{ self.shaders.?[i], program });
            return 1;
        }
    }
    gl.LinkProgram(program);

    // SAFETY: assigned right after by OpenGL
    var info_length: gl.sizei = undefined;
    gl.GetProgramiv(program, gl.INFO_LOG_LENGTH, @ptrCast(&info_length));
    if (info_length > 0) {
        const info_log: [*:0]gl.char = common.allocator.allocSentinel(gl.char, @intCast(info_length - 1), 0) catch |err| {
            log.err("Failed to allocate memory for program info log: {any}", .{err});
            return 1;
        };
        defer common.allocator.free(info_log[0..@intCast(info_length) :0]);

        gl.GetProgramInfoLog(program, info_length, &info_length, info_log);
        log.info("Program {d}:{?s} info:\n{s}", .{ program, self.path, info_log });

        // SAFETY: assigned right after by OpenGL
        var success: gl.int = undefined;
        gl.GetProgramiv(program, gl.LINK_STATUS, @ptrCast(&success));
        if (success == 0) {
            log.err("Program {d} linking failed", .{program});
            return 1;
        }
    }
    return 0;
}

fn updateBufferIndexInfo(buffer_type: BufferType, options: struct { buffer: gl.uint, index: gl.uint }) void {
    const buffer = options.buffer;
    const index = options.index;
    const c_state = state.getPtr(current.context) orelse return;
    if (buffer == 0) { //un-bind
        c_state.indexed_buffer_bindings.put(buffer_type, 0);
    } else {
        const existing = c_state.indexed_buffer_bindings.get(buffer_type) orelse 0;
        c_state.indexed_buffer_bindings.put(buffer_type, existing | index);
    }
}

pub export fn glBindBufferBase(target: gl.@"enum", index: gl.uint, buffer: gl.uint) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    gl.BindBufferBase(target, index, buffer);
    if (gl.GetError() == gl.NO_ERROR) {
        updateBufferIndexInfo(@fromBackingInt(@intCast(target)), .{ .buffer = buffer, .index = index });
    }
}

pub export fn glBindBufferRange(target: gl.@"enum", index: gl.uint, buffer: gl.uint, offset: gl.intptr, size: gl.sizeiptr) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    gl.BindBufferRange(target, index, buffer, offset, size);
    if (gl.GetError() == gl.NO_ERROR) {
        updateBufferIndexInfo(@fromBackingInt(@intCast(target)), .{ .buffer = buffer, .index = index });
    }
}

pub export fn glCreateShader(stage: gl.@"enum") callconv(.c) gl.uint {
    if (current == no_service) {
        noContextError(@src());
        return 0;
    }

    const new_platform_source = gl.CreateShader(stage);

    const ref: frontend.Shader.Stage.Ref = @fromBackingInt(@intCast(new_platform_source));
    if (current.Shaders.appendUntagged(ref)) |new| {
        if (new.new) {
            new.container.ref = ref;
            new.container.stage = @fromBackingInt(@intCast(stage));
            new.container.compileHost = defaultCompileShader;
            new.container.currentSourceHost = defaultGetCurrentSource;
            new.container.context = current;
            new.container.language = decls.shaders.LanguageType.GLSL;
        }
        new.stored.init(new.container);
    } else |err| {
        log.warn("Failed to add shader source {x} cache: {any}", .{ new_platform_source, err });
    }

    return new_platform_source;
}

pub export fn glCreateShaderProgramv(stage: gl.@"enum", count: gl.sizei, sources: [*][*:0]const gl.char) callconv(.c) gl.uint {
    if (current == no_service) {
        noContextError(@src());
        return 0;
    }

    const source_type: decls.shaders.StageType = @fromBackingInt(@intCast(stage));
    const new_platform_program = gl.CreateShaderProgramv(stage, count, sources);
    const new_platform_sources = common.allocator.alloc(gl.uint, @intCast(count)) catch |err| {
        log.err("Failed to allocate memory for shader sources: {any}", .{err});
        return 0;
    };
    defer common.allocator.free(new_platform_sources);

    // SAFETY: assigned right after by OpenGL
    var source_count: c_int = undefined;
    gl.GetAttachedShaders(new_platform_program, count, &source_count, new_platform_sources.ptr);
    std.debug.assert(source_count == 1);
    var lengths = common.allocator.alloc(usize, 1) catch |err| {
        log.err("Failed to allocate memory for shader sources lengths: {any}", .{err});
        return 0;
    };
    lengths[0] = std.mem.len(sources[0]);

    current.stageCreateUntagged(decls.shaders.StagePayload{
        .ref = @intCast(new_platform_sources[0]),
        .stage = source_type,
        .count = @intCast(count),
        .sources = sources,
        .lengths = lengths.ptr,
        .compile = defaultCompileShader,
        .currentSource = defaultGetCurrentSource,
        .language = decls.shaders.LanguageType.GLSL,
    }) catch |err| {
        log.warn("Failed to add shader source {x} cache: {any}", .{ new_platform_sources[0], err });
    };

    return new_platform_program;
}

/// Compile shaders with #include support
export fn glCompileShaderIncludeARB(shader: gl.uint, count: gl.sizei, paths: ?[*][*:0]const gl.char, lengths: ?[*:0]const gl.int) callconv(.c) void {
    gl.CompileShaderIncludeARB(shader, count, paths, lengths);
    if (gl.GetError() != gl.NO_ERROR) {
        return;
    }

    // Store the search paths for the shader
    wrapErrorHandling(actions.updateSearchPaths, .{ shader, count, paths, lengths });
}

export fn glCompileShader(shader: gl.uint) callconv(.c) void {
    gl.CompileShader(shader);
    if (gl.GetError() != gl.NO_ERROR) {
        return;
    }

    // Store the search paths for the shader
    wrapErrorHandling(actions.updateSearchPaths, .{ shader, 0, null, null });
}

pub export fn glCreateProgram() callconv(.c) gl.uint {
    if (current == no_service) {
        noContextError(@src());
        return 0;
    }

    const new_platform_program = gl.CreateProgram();
    current.programCreateUntagged(decls.shaders.ProgramPayload{
        .ref = @intCast(new_platform_program),
        .link = defaultLink,
        .context = current,
    }) catch |err| {
        log.warn("Failed to add program {x} to storage: {any}", .{ new_platform_program, err });
    };

    return new_platform_program;
}

pub export fn glAttachShader(program: gl.uint, shader: gl.uint) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    current.programAttachStage(@fromBackingInt(@intCast(program)), @fromBackingInt(@intCast(shader))) catch |err| {
        log.err("Failed to attach shader {x} to program {x}: {any}", .{ shader, program, err });
    };

    gl.AttachShader(program, shader);
}

pub export fn glBindTexture(target: gl.@"enum", texture: gl.uint) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    gl.BindTexture(target, texture);
    if (gl.GetError() == gl.NO_ERROR) {
        const c_state = state.getPtr(current.context) orelse return;
        c_state.tex_target.put(common.allocator, @intCast(texture), target) catch {};
    }
}

pub export fn glDetachShader(program: gl.uint, shader: gl.uint) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    current.programDetachStage(@fromBackingInt(@intCast(program)), @fromBackingInt(@intCast(shader))) catch |err| {
        log.err("Failed to detach shader {x} from program {x}: {any}", .{ shader, program, err });
    };

    gl.DetachShader(program, shader);
}

//
//#region Texture binding functions
//

pub export fn glDeleteTextures(n: gl.sizei, textures: [*]gl.uint) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    gl.DeleteTextures(n, textures);
    const c_state = state.getPtr(current.context) orelse return;
    if (n > 0)
        for (textures[0..@intCast(n)]) |texture| {
            _ = c_state.tex_buffers.remove(@intCast(texture));
            _ = c_state.tex_target.remove(@intCast(texture));
        };
}

pub export fn glTexBuffer(target: gl.@"enum", internal_format: gl.@"enum", buffer: gl.uint) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    gl.TexBuffer(target, internal_format, buffer);
    if (gl.GetError() == gl.NO_ERROR) {
        // SAFETY: assigned right after
        var texture: gl.int = undefined;
        gl.GetIntegerv(gl.TEXTURE_BINDING_BUFFER, @ptrCast(&texture));
        if (texture > 0) {
            const c_state = state.getPtr(current.context) orelse return;
            c_state.tex_buffers.put(common.allocator, @intCast(texture), buffer) catch {};
        }
    }
}

pub export fn glTexImage2D(
    target: gl.@"enum",
    level: gl.int,
    internal_format: gl.int,
    width: gl.sizei,
    height: gl.sizei,
    border: gl.int,
    format: gl.@"enum",
    _type: gl.@"enum",
    pixels: ?*const anyopaque,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    gl.TexImage2D(target, level, internal_format, width, height, border, format, _type, pixels);
    if (gl.GetError() == gl.NO_ERROR) {
        const c_state = state.getPtr(current.context) orelse return;
        // SAFETY: assigned right below
        var texture: gl.int = undefined;
        gl.GetIntegerv(gl.TEXTURE_BINDING_2D, (&texture)[0..1]);
        c_state.tex_target.put(common.allocator, @intCast(texture), target) catch {};
    }
}

pub export fn glTexImage3D(
    target: gl.@"enum",
    level: gl.int,
    internal_format: gl.int,
    width: gl.sizei,
    height: gl.sizei,
    depth: gl.sizei,
    border: gl.int,
    format: gl.@"enum",
    _type: gl.@"enum",
    pixels: ?*const anyopaque,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    gl.TexImage3D(target, level, internal_format, width, height, depth, border, format, _type, pixels);
    if (gl.GetError() == gl.NO_ERROR) {
        const c_state = state.getPtr(current.context) orelse return;
        // SAFETY: assigned right below
        var texture: gl.int = undefined;
        gl.GetIntegerv(gl.TEXTURE_BINDING_3D, (&texture)[0..1]);
        c_state.tex_target.put(common.allocator, @intCast(texture), target) catch {};
    }
}

pub export fn glTexSubImage2D(
    target: gl.@"enum",
    level: gl.int,
    xoffset: gl.int,
    yoffset: gl.int,
    width: gl.sizei,
    height: gl.sizei,
    format: gl.@"enum",
    _type: gl.@"enum",
    pixels: ?*const anyopaque,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    gl.TexSubImage2D(target, level, xoffset, yoffset, width, height, format, _type, pixels);
    if (gl.GetError() == gl.NO_ERROR) {
        const c_state = state.getPtr(current.context) orelse return;
        // SAFETY: assigned right below
        var texture: gl.int = undefined;
        gl.GetIntegerv(gl.TEXTURE_BINDING_2D, (&texture)[0..1]);
        c_state.tex_target.put(common.allocator, @intCast(texture), target) catch {};
    }
}

pub export fn glTexSubImage3D(
    target: gl.@"enum",
    level: gl.int,
    xoffset: gl.int,
    yoffset: gl.int,
    zoffset: gl.int,
    width: gl.sizei,
    height: gl.sizei,
    depth: gl.sizei,
    format: gl.@"enum",
    _type: gl.@"enum",
    pixels: ?*const anyopaque,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    gl.TexSubImage3D(target, level, xoffset, yoffset, zoffset, width, height, depth, format, _type, pixels);
    if (gl.GetError() == gl.NO_ERROR) {
        const c_state = state.getPtr(current.context) orelse return;
        // SAFETY: assigned right below
        var texture: gl.int = undefined;
        gl.GetIntegerv(gl.TEXTURE_BINDING_3D, (&texture)[0..1]);
        c_state.tex_target.put(common.allocator, @intCast(texture), target) catch {};
    }
}

pub export fn glTexImage1D(
    target: gl.@"enum",
    level: gl.int,
    internal_format: gl.int,
    width: gl.sizei,
    border: gl.int,
    format: gl.@"enum",
    _type: gl.@"enum",
    pixels: ?*const anyopaque,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    gl.TexImage1D(target, level, internal_format, width, border, format, _type, pixels);
    if (gl.GetError() == gl.NO_ERROR) {
        const c_state = state.getPtr(current.context) orelse return;
        // SAFETY: assigned right below
        var texture: gl.int = undefined;
        gl.GetIntegerv(gl.TEXTURE_BINDING_1D, (&texture)[0..1]);
        c_state.tex_target.put(common.allocator, @intCast(texture), target) catch {};
    }
}

pub export fn glTexImage2DMultisample(
    target: gl.@"enum",
    samples: gl.sizei,
    internal_format: gl.uint,
    width: gl.sizei,
    height: gl.sizei,
    fixed_sample_locations: gl.boolean,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    gl.TexImage2DMultisample(target, samples, internal_format, width, height, fixed_sample_locations);
    if (gl.GetError() == gl.NO_ERROR) {
        const c_state = state.getPtr(current.context) orelse return;
        // SAFETY: assigned right below
        var texture: gl.int = undefined;
        gl.GetIntegerv(gl.TEXTURE_BINDING_2D_MULTISAMPLE, (&texture)[0..1]);
        c_state.tex_target.put(common.allocator, @intCast(texture), target) catch {};
    }
}

pub export fn glTexImage3DMultisample(
    target: gl.@"enum",
    samples: gl.sizei,
    internal_format: gl.uint,
    width: gl.sizei,
    height: gl.sizei,
    depth: gl.sizei,
    fixed_sample_locations: gl.boolean,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    gl.TexImage3DMultisample(target, samples, internal_format, width, height, depth, fixed_sample_locations);
    if (gl.GetError() == gl.NO_ERROR) {
        const c_state = state.getPtr(current.context) orelse return;
        // SAFETY: assigned right below
        var texture: gl.int = undefined;
        gl.GetIntegerv(gl.TEXTURE_BINDING_3D, (&texture)[0..1]);
        c_state.tex_target.put(common.allocator, @intCast(texture), target) catch {};
    }
}

pub export fn glCompressedTexImage2D(
    target: gl.@"enum",
    level: gl.int,
    internal_format: gl.uint,
    width: gl.sizei,
    height: gl.sizei,
    border: gl.int,
    image_size: gl.sizei,
    data: ?*const anyopaque,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    gl.CompressedTexImage2D(target, level, internal_format, width, height, border, image_size, data);
    if (gl.GetError() == gl.NO_ERROR) {
        const c_state = state.getPtr(current.context) orelse return;
        // SAFETY: assigned right below
        var texture: gl.int = undefined;
        gl.GetIntegerv(gl.TEXTURE_BINDING_2D, (&texture)[0..1]);
        c_state.tex_target.put(common.allocator, @intCast(texture), target) catch {};
    }
}

pub export fn glCompressedTexImage3D(
    target: gl.@"enum",
    level: gl.int,
    internal_format: gl.uint,
    width: gl.sizei,
    height: gl.sizei,
    depth: gl.sizei,
    border: gl.int,
    image_size: gl.sizei,
    data: ?*const anyopaque,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    gl.CompressedTexImage3D(target, level, internal_format, width, height, depth, border, image_size, data);
    if (gl.GetError() == gl.NO_ERROR) {
        const c_state = state.getPtr(current.context) orelse return;
        // SAFETY: assigned right below
        var texture: gl.int = undefined;
        gl.GetIntegerv(gl.TEXTURE_BINDING_3D, (&texture)[0..1]);
        c_state.tex_target.put(common.allocator, @intCast(texture), target) catch {};
    }
}

pub export fn glCompressedTexSubImage2D(
    target: gl.@"enum",
    level: gl.int,
    xoffset: gl.int,
    yoffset: gl.int,
    width: gl.sizei,
    height: gl.sizei,
    format: gl.@"enum",
    image_size: gl.sizei,
    data: ?*const anyopaque,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    gl.CompressedTexSubImage2D(target, level, xoffset, yoffset, width, height, format, image_size, data);
    if (gl.GetError() == gl.NO_ERROR) {
        const c_state = state.getPtr(current.context) orelse return;
        // SAFETY: assigned right below
        var texture: gl.int = undefined;
        gl.GetIntegerv(gl.TEXTURE_BINDING_2D, (&texture)[0..1]);
        c_state.tex_target.put(common.allocator, @intCast(texture), target) catch {};
    }
}

pub export fn glCompressedTexSubImage3D(
    target: gl.@"enum",
    level: gl.int,
    xoffset: gl.int,
    yoffset: gl.int,
    zoffset: gl.int,
    width: gl.sizei,
    height: gl.sizei,
    depth: gl.sizei,
    format: gl.@"enum",
    image_size: gl.sizei,
    data: ?*const anyopaque,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    gl.CompressedTexSubImage3D(target, level, xoffset, yoffset, zoffset, width, height, depth, format, image_size, data);
    if (gl.GetError() == gl.NO_ERROR) {
        const c_state = state.getPtr(current.context) orelse return;
        // SAFETY: assigned right below
        var texture: gl.int = undefined;
        gl.GetIntegerv(gl.TEXTURE_BINDING_3D, (&texture)[0..1]);
        c_state.tex_target.put(common.allocator, @intCast(texture), target) catch {};
    }
}

pub export fn glTextureSubImage2D(
    texture: gl.uint,
    level: gl.int,
    xoffset: gl.int,
    yoffset: gl.int,
    width: gl.sizei,
    height: gl.sizei,
    format: gl.@"enum",
    _type: gl.@"enum",
    pixels: ?*const anyopaque,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    gl.TextureSubImage2D(texture, level, xoffset, yoffset, width, height, format, _type, pixels);
    if (gl.GetError() == gl.NO_ERROR) {
        const c_state = state.getPtr(current.context) orelse return;
        c_state.tex_target.put(common.allocator, @intCast(texture), format) catch {};
    }
}

pub export fn glTextureSubImage3D(
    texture: gl.uint,
    level: gl.int,
    xoffset: gl.int,
    yoffset: gl.int,
    zoffset: gl.int,
    width: gl.sizei,
    height: gl.sizei,
    depth: gl.sizei,
    format: gl.@"enum",
    _type: gl.@"enum",
    pixels: ?*const anyopaque,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    gl.TextureSubImage3D(texture, level, xoffset, yoffset, zoffset, width, height, depth, format, _type, pixels);
    if (gl.GetError() == gl.NO_ERROR) {
        const c_state = state.getPtr(current.context) orelse return;
        c_state.tex_target.put(common.allocator, @intCast(texture), format) catch {};
    }
}

pub export fn glTexStorage1D(
    target: gl.@"enum",
    levels: gl.sizei,
    internal_format: gl.uint,
    width: gl.sizei,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    gl.TexStorage1D(target, levels, internal_format, width);
    if (gl.GetError() == gl.NO_ERROR) {
        const c_state = state.getPtr(current.context) orelse return;
        // SAFETY: assigned right below
        var texture: gl.int = undefined;
        gl.GetIntegerv(gl.TEXTURE_BINDING_1D, (&texture)[0..1]);
        c_state.tex_target.put(common.allocator, @intCast(texture), target) catch {};
    }
}

pub export fn glTexStorage2D(
    target: gl.@"enum",
    levels: gl.sizei,
    internal_format: gl.uint,
    width: gl.sizei,
    height: gl.sizei,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    gl.TexStorage2D(target, levels, internal_format, width, height);
    if (gl.GetError() == gl.NO_ERROR) {
        const c_state = state.getPtr(current.context) orelse return;
        // SAFETY: assigned right below
        var texture: gl.int = undefined;
        gl.GetIntegerv(gl.TEXTURE_BINDING_2D, (&texture)[0..1]);
        c_state.tex_target.put(common.allocator, @intCast(texture), target) catch {};
    }
}

pub export fn glTexStorage3D(
    target: gl.@"enum",
    levels: gl.sizei,
    internal_format: gl.uint,
    width: gl.sizei,
    height: gl.sizei,
    depth: gl.sizei,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    gl.TexStorage3D(target, levels, internal_format, width, height, depth);
    if (gl.GetError() == gl.NO_ERROR) {
        const c_state = state.getPtr(current.context) orelse return;
        // SAFETY: assigned right below
        var texture: gl.int = undefined;
        gl.GetIntegerv(gl.TEXTURE_BINDING_3D, (&texture)[0..1]);
        c_state.tex_target.put(common.allocator, @intCast(texture), target) catch {};
    }
}

pub export fn glTexStorage2DMultisample(
    target: gl.@"enum",
    samples: gl.sizei,
    internal_format: gl.uint,
    width: gl.sizei,
    height: gl.sizei,
    fixed_sample_locations: gl.boolean,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    gl.TexStorage2DMultisample(target, samples, internal_format, width, height, fixed_sample_locations);
    if (gl.GetError() == gl.NO_ERROR) {
        const c_state = state.getPtr(current.context) orelse return;
        // SAFETY: assigned right below
        var texture: gl.int = undefined;
        gl.GetIntegerv(gl.TEXTURE_BINDING_2D_MULTISAMPLE, (&texture)[0..1]);
        c_state.tex_target.put(common.allocator, @intCast(texture), target) catch {};
    }
}

pub export fn glTexStorage3DMultisample(
    target: gl.@"enum",
    samples: gl.sizei,
    internal_format: gl.uint,
    width: gl.sizei,
    height: gl.sizei,
    depth: gl.sizei,
    fixed_sample_locations: gl.boolean,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    gl.TexStorage3DMultisample(target, samples, internal_format, width, height, depth, fixed_sample_locations);
    if (gl.GetError() == gl.NO_ERROR) {
        const c_state = state.getPtr(current.context) orelse return;
        // SAFETY: assigned right below
        var texture: gl.int = undefined;
        gl.GetIntegerv(gl.TEXTURE_BINDING_3D, (&texture)[0..1]);
        c_state.tex_target.put(common.allocator, @intCast(texture), target) catch {};
    }
}

pub export fn glTextureStorage2D(
    texture: gl.uint,
    levels: gl.sizei,
    internal_format: gl.uint,
    width: gl.sizei,
    height: gl.sizei,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    gl.TextureStorage2D(texture, levels, internal_format, width, height);
    if (gl.GetError() == gl.NO_ERROR) {
        const c_state = state.getPtr(current.context) orelse return;
        c_state.tex_target.put(common.allocator, @intCast(texture), internal_format) catch {};
    }
}

pub export fn glTextureStorage3D(
    texture: gl.uint,
    levels: gl.sizei,
    internal_format: gl.uint,
    width: gl.sizei,
    height: gl.sizei,
    depth: gl.sizei,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    gl.TextureStorage3D(texture, levels, internal_format, width, height, depth);
    if (gl.GetError() == gl.NO_ERROR) {
        const c_state = state.getPtr(current.context) orelse return;
        c_state.tex_target.put(common.allocator, @intCast(texture), internal_format) catch {};
    }
}

pub export fn glTextureStorage2DMultisample(
    texture: gl.uint,
    samples: gl.sizei,
    internal_format: gl.uint,
    width: gl.sizei,
    height: gl.sizei,
    fixed_sample_locations: gl.boolean,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    gl.TextureStorage2DMultisample(texture, samples, internal_format, width, height, fixed_sample_locations);
    if (gl.GetError() == gl.NO_ERROR) {
        const c_state = state.getPtr(current.context) orelse return;
        c_state.tex_target.put(common.allocator, @intCast(texture), internal_format) catch {};
    }
}

pub export fn glTextureStorage3DMultisample(
    texture: gl.uint,
    samples: gl.sizei,
    internal_format: gl.uint,
    width: gl.sizei,
    height: gl.sizei,
    depth: gl.sizei,
    fixed_sample_locations: gl.boolean,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    gl.TextureStorage3DMultisample(texture, samples, internal_format, width, height, depth, fixed_sample_locations);
    if (gl.GetError() == gl.NO_ERROR) {
        const c_state = state.getPtr(current.context) orelse return;
        c_state.tex_target.put(common.allocator, @intCast(texture), internal_format) catch {};
    }
}

pub export fn glCompressedTextureSubImage1D(
    texture: gl.uint,
    level: gl.int,
    xoffset: gl.int,
    width: gl.sizei,
    format: gl.@"enum",
    image_size: gl.sizei,
    data: ?*const anyopaque,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    gl.CompressedTextureSubImage1D(texture, level, xoffset, width, format, image_size, data);
    if (gl.GetError() == gl.NO_ERROR) {
        const c_state = state.getPtr(current.context) orelse return;
        c_state.tex_target.put(common.allocator, @intCast(texture), format) catch {};
    }
}

pub export fn glCompressedTextureSubImage2D(
    texture: gl.uint,
    level: gl.int,
    xoffset: gl.int,
    yoffset: gl.int,
    width: gl.sizei,
    height: gl.sizei,
    format: gl.@"enum",
    image_size: gl.sizei,
    data: ?*const anyopaque,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    gl.CompressedTextureSubImage2D(texture, level, xoffset, yoffset, width, height, format, image_size, data);
    if (gl.GetError() == gl.NO_ERROR) {
        const c_state = state.getPtr(current.context) orelse return;
        c_state.tex_target.put(common.allocator, @intCast(texture), format) catch {};
    }
}

pub export fn glCompressedTextureSubImage3D(
    texture: gl.uint,
    level: gl.int,
    xoffset: gl.int,
    yoffset: gl.int,
    zoffset: gl.int,
    width: gl.sizei,
    height: gl.sizei,
    depth: gl.sizei,
    format: gl.@"enum",
    image_size: gl.sizei,
    data: ?*const anyopaque,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    gl.CompressedTextureSubImage3D(texture, level, xoffset, yoffset, zoffset, width, height, depth, format, image_size, data);
    if (gl.GetError() == gl.NO_ERROR) {
        const c_state = state.getPtr(current.context) orelse return;
        c_state.tex_target.put(common.allocator, @intCast(texture), format) catch {};
    }
}

//#endregion

pub const errors = struct {
    pub fn workspacePath(path: anytype, err: anytype) void {
        log.warn("Failed to add workspace path {s}: {any}", .{ path, err });
    }
    pub fn removeWorkspacePath(path: anytype, err: anytype) void {
        log.warn("Failed to remove workspace path {s}: {any}", .{ path, err });
    }
    pub fn tag(label: String, name: gl.uint, index: usize, err: anytype) void {
        log.err("Failed to assign tag {s} for {d} index {d}: {any}", .{ label, name, index, err });
    }
};

fn realLength(length: gl.sizei, label: ?CString) usize {
    if (length < 0) {
        // Then label is null-terminated and length is ignored.
        return std.mem.len(label.?);
    } else {
        return @intCast(length);
    }
}

/// Label expressed as fragment.frag or separately for each part like 0:include.glsl;1:program.frag
/// 0 is index of shader source part
/// include.glsl is tag for shader source part
/// Tags for program parts are separated by ;
///
/// To permit using same virtual path for multiple shader sources use
/// l0:path/to/file.glsl
/// To purge all previous source parts linked with this path use
/// p0:path/to/file.glsl
/// To link with a physical file, use virtual path relative to some workspace root. Use `glDebugMessageInsert`, `glGetObjectLabel` ,
/// `deshaderPhysicalWorkspace` or `#pragma deshader workspace` to set workspace roots.
pub export fn glObjectLabel(identifier: gl.@"enum", name: gl.uint, length: gl.sizei, label: ?CString) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    if (label == null) {
        // Then the tag is meant to be removed.
        switch (identifier) {
            gl.PROGRAM => current.Programs.untagIndex(@fromBackingInt(@intCast(name)), 0) catch |err| {
                log.warn("Failed to remove tag for program {x}: {any}", .{ name, err });
            },
            gl.SHADER => current.Shaders.untagAll(@fromBackingInt(@intCast(name))) catch |err| {
                log.warn("Failed to remove all tags for shader {x}: {any}", .{ name, err });
            },
            else => {}, // TODO support other objects?
        }
    } else {
        const real_length = realLength(length, label);
        switch (identifier) {
            gl.SHADER => {
                if (std.mem.indexOfScalar(u8, label.?[0..128], ':') != null) {
                    var it = std.mem.splitScalar(u8, label.?[0..real_length], ';');
                    while (it.next()) |current_p| {
                        var it2 = std.mem.splitScalar(u8, current_p, ':');
                        var first = it2.first();
                        var behavior = decls.shaders.ExistsBehavior.Error;
                        switch (first[0]) {
                            'l' => {
                                first = first[1..first.len];
                                behavior = .Link;
                            },
                            'p' => {
                                first = first[1..first.len];
                                behavior = .Overwrite;
                            },
                            else => {},
                        }
                        const index = std.fmt.parseUnsigned(usize, first, 10) catch std.math.maxInt(usize);
                        const tag = it2.next();
                        if (tag == null or index == std.math.maxInt(usize)) {
                            log.err("Failed to parse tag {s} for shader {x}", .{ current_p, name });
                            continue;
                        }
                        _ = current.Shaders.assignTag(@fromBackingInt(@intCast(name)), index, tag.?, behavior) catch |err|
                            errors.tag(label.?[0..real_length], name, index, err);
                    }
                } else {
                    _ = current.Shaders.assignTag(@fromBackingInt(@intCast(name)), 0, label.?[0..real_length], .Error) catch |err|
                        errors.tag(label.?[0..real_length], name, 0, err);
                }
            },
            gl.PROGRAM => _ = current.Programs.assignTag(@fromBackingInt(@intCast(name)), 0, label.?[0..real_length], .Error) catch |err|
                errors.tag(label.?[0..real_length], name, 0, err),
            else => {}, // TODO support other objects?
        }
    }
    callIfLoaded("ObjectLabel", .{ identifier, name, length, label orelse @as([*:0]const u8, "") });
}

/// Set `size`, `identifier` and `name` to 0 to use this function for mapping physical paths to virtual paths.
/// Set `physical` to null to remove all mappings for that virtual path.
///
/// **NOTE**: the original signature is `glGetObjectLabel(identifier: @"enum", name: uint, bufSize: sizei, length: [*c]sizei, label: [*c]char)`
pub export fn glGetObjectLabel(_identifier: gl.@"enum", _name: gl.uint, _size: gl.sizei, virtual: CString, physical: CString) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    if (_identifier == 0 and _name == 0 and _size == 0) {
        if (@intFromPtr(virtual) != 0) {
            if (@intFromPtr(virtual) != 0) {
                current.mapPhysicalToVirtual(std.mem.span(virtual), .{ .sources = .{ .name = .{ .tagged = std.mem.span(physical) } } }) catch |err|
                    errors.workspacePath(virtual, err);
            } else {
                current.clearWorkspacePaths();
            }
        }
    } else {
        callIfLoaded("GetObjectLabel", .{ _identifier, _name, _size, hardCast([*c]gl.sizei, virtual), hardCast([*c]gl.char, physical) });
    }
}

fn hardCast(comptime T: type, val: anytype) T {
    return @as(T, @ptrCast(@alignCast(@constCast(val))));
}

fn namedStringSourceAlloc(_: *decls.types.Service, _: ?*anyopaque, _: usize, path: ?CString, length: usize) callconv(.c) ?CString {
    if (path) |p| {

        // SAFETY: assigned right after by OpenGL
        var result_len: gl.int = undefined;
        gl.GetNamedStringivARB(@intCast(length), p, gl.NAMED_STRING_LENGTH_ARB, &result_len);
        const result = common.allocator.allocSentinel(u8, @intCast(result_len), 0) catch |err| {
            log.warn("Failed to allocate memory for named string {s}: {any}", .{ p[0..length], err });
            return null;
        };
        gl.GetNamedStringARB(@intCast(length), p, result_len, &result_len, result.ptr);
        if (gl.GetError() != gl.NO_ERROR) {
            log.warn("Failed to get named string {s}", .{p[0..length]});
            common.allocator.free(result);
            return null;
        }
        return result;
    }
    return null;
}

fn freeNamedString(_: usize, _: ?*anyopaque, string: CString) callconv(.c) void {
    common.allocator.free(std.mem.span(string));
}

/// Named strings from ARB_shading_language_include can be used for labeling shader source files ("parts" in Deshader)
pub export fn glNamedStringARB(_type: gl.@"enum", _namelen: gl.int, _name: ?CString, _stringlen: gl.int, _string: ?CString) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    if (_string) |s| if (_name) |n|
        wrapErrorHandling(actions.createNamedString, .{actions.CreateNamedStringOptions{
            .namelen = _namelen,
            .name = n,
            .stringlen = _stringlen,
            .string = s,
        }});

    callIfLoaded("NamedStringARB", .{ _type, _namelen, _name, _stringlen, _string });
}

/// use glDebugMessageInsert with these parameters to set workspace root
/// source = GL_DEBUG_SOURCE_APPLICATION
/// type = DEBUG_TYPE_OTHER
/// severity = GL_DEBUG_SEVERITY_HIGH
/// buf = /real/absolute/workspace/root<-/virtual/workspace/root
///
/// id = 0xde5ade4 == 233156068 => add workspace
/// id = 0xde5ade5 == 233156069 => remove workspace with the name specified in `buf` or remove all (when buf == null)
pub export fn glDebugMessageInsert(
    source: gl.@"enum",
    _type: gl.@"enum",
    id: gl.uint,
    severity: gl.@"enum",
    length: gl.sizei,
    buf: ?[*:0]const gl.char,
) callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    if (source == gl.DEBUG_SOURCE_APPLICATION and _type == gl.DEBUG_TYPE_OTHER and severity == gl.DEBUG_SEVERITY_HIGH) {
        switch (id) {
            ids.COMMAND_WORKSPACE_ADD => {
                if (buf != null) { //Add
                    const real_length = realLength(length, buf);
                    var it = std.mem.splitSequence(u8, buf.?[0..real_length], "<-");
                    if (it.next()) |real_path| {
                        if (it.next()) |virtual_path| {
                            current.mapPhysicalToVirtual(real_path, .{ .sources = .{ .name = .{ .tagged = virtual_path } } }) catch |err|
                                errors.workspacePath(buf.?[0..real_length], err);
                        } else errors.workspacePath(buf.?[0..real_length], error.@"No virtual path specified");
                    } else errors.workspacePath(buf.?[0..real_length], error.@"No real path specified");
                }
            },
            ids.COMMAND_WORKSPACE_REMOVE => if (buf == null) { //Remove all
                current.clearWorkspacePaths();
            } else { //Remove
                const real_length = realLength(length, buf);
                var it = std.mem.splitSequence(u8, buf.?[0..real_length], "<-");
                if (it.next()) |real_path| {
                    if (!(current.removeWorkspacePath(real_path, if (it.next()) |v| frontend.ResourceLocator.parse(v) catch |err|
                        return errors.removeWorkspacePath(buf.?[0..real_length], err) else null) catch false))
                    {
                        errors.removeWorkspacePath(buf.?[0..real_length], error.@"No such real path in workspace");
                    }
                }
            },
            ids.COMMAND_VERSION => {
                main.deshaderVersion(@ptrCast(@alignCast(@constCast(buf))));
            },
            else => {},
        }
    }
    callIfLoaded("DebugMessageInsert", .{ source, _type, id, severity, length, buf orelse @as([*:0]const u8, "") });
}

/// Calls a function from the OpenGL context if it is available
pub fn callIfLoaded(comptime proc: String, a: anytype) VoidOrOptional(ReturnType(@field(gl, proc))) {
    const proc_proc = @field(gl, proc);
    const proc_ret = ReturnType(proc_proc);
    const target_args = @typeInfo(@TypeOf(proc_proc)).@"fn".param_types.len;
    const source_args = @typeInfo(@TypeOf(a)).@"struct".field_types.len;
    if (target_args != source_args) {
        @compileError("Parameter count mismatch in callIfLoaded(\"" ++ proc ++ "\",...). Expected " ++
            (@as(u8, @truncate(target_args)) + '0') ++ ", got " ++ (@as(u8, @truncate(source_args)) + '0'));
    }
    // would need @coercesTo
    // inline for (@typeInfo(@TypeOf(proc_proc)).@"fn".params, a, 0..) |dest, source, i| {
    //     comptime {
    //         if ( dest.type != @TypeOf(source)) {
    //             @compileError("Parameter " ++ [_]u8{@as(u8, @truncate(i)) + '0'} ++ " type mismatch in callIfLoaded(" ++ proc ++ "). " ++
    //                 "Expected " ++ (if (dest.type) |t| @typeName(t) else "{no type}") ++ ", got " ++ @typeName(@TypeOf(source)));
    //         }
    //     }
    // }
    return if (isProcLoaded(proc)) @call(.auto, proc_proc, a) else voidOrNull(proc_ret);
}

pub fn isProcLoaded(comptime proc: String) bool {
    return if (state.getPtr(current.context)) |s| @intFromPtr(@field(s.proc_table, proc)) != 0 else false;
}

fn VoidOrOptional(comptime t: type) type {
    return if (t == void) void else ?t;
}

fn voidOrNull(comptime t: type) if (t == void) void else null {
    if (t != void) return null;
}

fn ReturnType(t: anytype) type {
    const t_type = @TypeOf(t);
    var fn_type = @typeInfo(if (t_type == type) t else t_type);
    switch (fn_type) {
        .pointer => |p| fn_type = @typeInfo(p.child),
        else => {},
    }
    return fn_type.@"fn".return_type.?;
}

const ids_array = blk: {
    const ids_decls = @typeInfo(ids).@"struct".decl_names;
    var command_count = 0;
    @setEvalBranchQuota(2000);
    for (ids_decls) |decl| {
        if (std.mem.startsWith(u8, decl, "COMMAND_")) {
            command_count += 1;
        }
    }
    var vals: [command_count]c_uint = undefined;
    var i = 0;
    @setEvalBranchQuota(5000);
    for (ids_decls) |decl| {
        if (std.mem.startsWith(u8, decl, "COMMAND_")) {
            vals[i] = @field(ids, decl);
            i += 1;
        }
    }
    break :blk vals;
};

/// Fallback for compatibility with OpenGL < 4.3
/// Used from C when DESHADER_COMPATIBILITY is set
pub export fn glBufferData(_target: gl.@"enum", _size: gl.sizeiptr, _data: ?*const anyopaque, _usage: gl.@"enum") callconv(.c) void {
    if (current == no_service) {
        noContextError(@src());
        return;
    }

    if (_target == 0) {
        @setEvalBranchQuota(5000);
        // Could be potentially a deshader command
        if (std.mem.indexOfScalar(c_uint, &ids_array, _usage) != null) {
            glDebugMessageInsert(gl.DEBUG_SOURCE_APPLICATION, gl.DEBUG_TYPE_OTHER, _usage, gl.DEBUG_SEVERITY_HIGH, @intCast(_size), @ptrCast(_data));
        }
    }
    gl.BufferData(_target, _size, _data, _usage);
}
//#endregion

//
//#region Context management
//

fn callConcatArgs(function: anytype, params: anytype, additional: anytype) ReturnType(@TypeOf(function)) {
    const ArgsT = std.meta.ArgsTuple(@typeInfo(@TypeOf(function)).pointer.child);
    // SAFETY: assigned in the loop
    var args_tuple: ArgsT = undefined;
    const params_len = @typeInfo(@TypeOf(params)).@"struct".field_types.len;
    const additional_len = @typeInfo(@TypeOf(additional)).@"struct".field_types.len;
    if (params_len + additional_len != @typeInfo(ArgsT).@"struct".field_types.len) {
        @compileError("The number of arguments does not match the function signature");
    }
    inline for (0..params_len + 1) |i| {
        if (i < params_len) {
            args_tuple[i] = params[i];
        } else {
            args_tuple[i] = additional[i - params_len];
        }
    }
    return @call(.auto, function, args_tuple);
}

fn callRestNull(function: anytype, params: anytype) ReturnType(@TypeOf(function)) {
    const ArgsT = std.meta.ArgsTuple(@typeInfo(@TypeOf(function)).pointer.child);

    // SAFETY: assigned in the loop
    var args_tuple: ArgsT = undefined;
    const params_len = @typeInfo(@TypeOf(params)).@"struct".field_types.len;
    inline for (0..@typeInfo(ArgsT).@"struct".field_types.len) |i| {
        if (i < params_len) {
            args_tuple[i] = params[i];
        } else {
            const t = @TypeOf(args_tuple[i]);
            switch (@typeInfo(t)) {
                .optional => {
                    args_tuple[i] = null;
                },
                .pointer => |p| {
                    if (p.is_allowzero) {
                        args_tuple[i] = null;
                    } else {
                        @compileError(std.fmt.comptimePrint("Argument {d} is {} and not allowzero.", .{ i, t }));
                    }
                },
                .int, .comptime_int => {
                    args_tuple[i] = 0;
                },
                else => {
                    @compileError(std.fmt.comptimePrint("Argument {d} is not nullable ({}).", .{ i, t }));
                },
            }
        }
    }
    return @call(.auto, function, args_tuple);
}

//TODO glSpecializeShader glShaderBinary
//TODO SGI context extensions
pub const context_procs = if (builtin.os.tag == .windows)
    struct {
        pub export fn wglMakeCurrent(hdc: *const anyopaque, context: ?*const anyopaque) c_int {
            const result = loaders.APIs.gl.wgl.make_current[0](hdc, context);
            wrapErrorHandling(makeCurrent, .{ loaders.APIs.gl.wgl, .{hdc}, context });
            return result;
        }

        pub export fn wglMakeContextCurrentARB(hReadDC: *const anyopaque, hDrawDC: *const anyopaque, hglrc: ?*const anyopaque) c_int {
            const result = loaders.APIs.gl.wgl.make_current[1](hReadDC, hDrawDC, hglrc);
            wrapErrorHandling(makeCurrent, .{ loaders.APIs.gl.wgl, .{hDrawDC}, hglrc });
            return result;
        }

        comptime { // also export as wglMakeContextCurrentEXT for compatibility
            @export(&wglMakeContextCurrentARB, .{ .name = "wglMakeContextCurrentEXT" });
        }

        // TODO force newest OpenGL version
        pub export fn wglCreateContextAttribsARB(hdc: *const anyopaque, share: *const anyopaque, attribs: ?[*]c_int) ?*const anyopaque {
            const result = loaders.APIs.gl.wgl.create[1](hdc, share, attribs);

            return result;
        }

        pub export fn wglCreateContext(hdc: *const anyopaque) ?*const anyopaque {
            const result = loaders.APIs.gl.wgl.create[0](hdc);

            return result;
        }

        pub export fn wglDeleteContext(context: *const anyopaque) bool {
            return deleteContext(context, loaders.APIs.gl.wgl, .{});
        }
    }
else
    struct {
        //#region Context functions
        pub export fn glXMakeCurrent(display: *const anyopaque, drawable: c_ulong, context: ?*const anyopaque) c_int {
            const result = loaders.APIs.gl.glX.make_current[0](display, drawable, context);
            wrapErrorHandling(makeCurrent, .{ loaders.APIs.gl.glX, .{ display, drawable }, context });
            return result;
        }

        pub export fn glXMakeContextCurrent(display: *const anyopaque, read: c_ulong, write: c_ulong, context: ?*const anyopaque) c_int {
            const result = loaders.APIs.gl.glX.make_current[1](display, read, write, context);
            wrapErrorHandling(makeCurrent, .{ loaders.APIs.gl.glX, .{ display, write }, context });
            return result;
        }

        pub export fn glXCreateContext(display: *const anyopaque, vis: *const anyopaque, share: *const anyopaque, direct: c_int) ?*const anyopaque {
            const result = loaders.APIs.gl.glX.create[0](display, vis, share, direct);
            return result;
        }

        pub export fn glXCreateNewContext(display: *const anyopaque, render_type: c_int, share: *const anyopaque, direct: c_int) ?*const anyopaque {
            const result = loaders.APIs.gl.glX.create[1](display, render_type, share, direct);
            return result;
        }

        pub export fn glXCreateContextAttribsARB(
            display: *const anyopaque,
            vis: *const anyopaque,
            share: *const anyopaque,
            direct: c_int,
            attribs: ?[*]const c_int,
        ) ?*const anyopaque {
            const result = loaders.APIs.gl.glX.create[2](display, vis, share, direct, attribs);
            return result;
        }

        pub export fn eglMakeCurrent(display: *const anyopaque, read: *const anyopaque, write: *const anyopaque, context: ?*const anyopaque) c_uint {
            const result = loaders.APIs.gl.egl.make_current[0](display, read, write, context);
            wrapErrorHandling(makeCurrent, .{ loaders.APIs.gl.egl, .{ display, read, write }, context });
            return result;
        }

        pub export fn eglCreateContext(
            display: *const anyopaque,
            config: *const anyopaque,
            share: *const anyopaque,
            attribs: ?[*]c_int,
        ) ?*const anyopaque {
            const result = loaders.APIs.gl.egl.create[0](display, config, share, attribs);
            return result;
        }
        //#endregion

        //#region Context destroy functions
        pub export fn glXDestroyContext(display: *const anyopaque, context: *const anyopaque) bool {
            return deleteContext(context, loaders.APIs.gl.glX, .{display});
        }

        pub export fn eglDestroyContext(display: *const anyopaque, context: *const anyopaque) bool {
            return deleteContext(context, loaders.APIs.gl.glX, .{display});
        }
        //#endregion
    };

pub fn supportCheck(extension_iterator: anytype) Support {
    var result: Support = .{
        .buffers = false,
        .include = false,
        .all_once = false,
    };
    while (extension_iterator.next()) |ex| {
        if (std.ascii.endsWithIgnoreCase(ex, "shader_storage_buffer_object")) {
            result.buffers = true;
        } else if (std.ascii.endsWithIgnoreCase(ex, "include_directive")) {
            result.include = true;
        } else if (std.ascii.endsWithIgnoreCase(ex, "language_include")) {
            result.include = true;
        }
    }
    return result;
}

noinline fn dumpProcTableErrors(c_state: *ContextState) void {
    var stderr_buf: [1024]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writer(common.io, &stderr_buf);
    const stderr = &stderr_writer.interface;
    stderr.writeAll("\n") catch {};
    inline for (@typeInfo(gl.ProcTable).@"struct".fields) |decl| {
        const p = @field(c_state.proc_table, decl.name);
        if (@typeInfo(@TypeOf(p)) == .pointer) {
            if (@intFromPtr(p) == 0) {
                stderr.writeAll(decl.name) catch {};
                stderr.writeAll("\n") catch {};
            }
        }
    }
    stderr.flush() catch {};
}

fn tagEvent(_: ?*const anyopaque, event: frontend.ResourceLocator.TagEvent, _: std.mem.Allocator) anyerror!void {
    const name = event.locator.name().?;
    callIfLoaded("ObjectLabel", .{
        @as(gl.@"enum", if (event.locator == .programs) gl.PROGRAM else gl.SHADER),
        @as(gl.uint, @intCast(event.ref)),
        @as(gl.int, if (event.action == .Assign) @intCast(name.len) else 0),
        (if (event.action == .Assign) name.ptr else null) orelse @as([*:0]const u8, ""),
    });
    if (event.action == .Assign) {
        deshaderDebugMessage(
            "Tagged {s} {x} with {s}",
            .{ if (event.locator == .programs) "program" else "shader", event.ref, name },
            gl.DEBUG_TYPE_OTHER,
            .info,
        );
    } else {
        deshaderDebugMessage(
            "Removed tag from {s}: {s} {x}",
            .{ if (event.locator == .programs) "program" else "shader", name, event.ref },
            gl.DEBUG_TYPE_OTHER,
            .info,
        );
    }
}

fn deshaderDebugMessage(comptime fmt: String, fmt_args: anytype, @"type": gl.@"enum", severity: std.log.Level) void {
    if (isProcLoaded("DebugMessageInsert")) blk: {
        const message = std.fmt.allocPrint(common.allocator, fmt, fmt_args) catch |err| {
            log.err("{}", .{err});
            break :blk;
        };
        defer common.allocator.free(message);
        gl.DebugMessageInsert(gl.DEBUG_SOURCE_THIRD_PARTY, @"type", 0, switch (severity) {
            .debug => gl.DEBUG_SEVERITY_NOTIFICATION,
            .err => gl.DEBUG_SEVERITY_HIGH,
            .info => gl.DEBUG_SEVERITY_LOW,
            .warn => gl.DEBUG_SEVERITY_MEDIUM,
        }, @intCast(message.len), message.ptr);
        return;
    }

    switch (severity) {
        .debug => log.debug(fmt, fmt_args),
        .err => log.err(fmt, fmt_args),
        .info => log.info(fmt, fmt_args),
        .warn => log.warn(fmt, fmt_args),
    }
}

fn setContext(gl_backend_union: loaders.GlBackend, context: ?*const anyopaque) void {
    switch (gl_backend_union) {
        inline else => |params, backend| {
            const gl_backend = @field(loaders.APIs.gl, @tagName(backend));
            if (gl_backend.get_current != null) {
                if (context) |c|
                    _ = callConcatArgs(gl_backend.make_current[0], params, .{c})
                else
                    _ = callRestNull(gl_backend.make_current[0], firstOrEmpty(params));

                wrapErrorHandling(makeCurrent, .{ gl_backend, params, context });
            }
        },
    }
}

/// Switches the context to `ctx` and returns the previous context.
///
/// NOTE: Do not switch context when rendering is currently in progress. Use `drawing_mutex` to synchronize.
fn switchContext(gl_backend_union: loaders.GlBackend, ctx: *const anyopaque) ?*const anyopaque {
    switch (gl_backend_union) {
        inline else => |params, backend| {
            const gl_backend = @field(loaders.APIs.gl, @tagName(backend));
            const make_current = gl_backend.make_current[0];

            // SAFETY: assigned right after by OpenGL or let the function actually return undefined
            var prev_context: ?*const anyopaque = undefined;

            if (gl_backend.get_current) |get_current| {
                prev_context = get_current();
            }

            const success = callConcatArgs(make_current, params, .{ctx});
            wrapErrorHandling(makeCurrent, .{ gl_backend, params, ctx });

            if (success == 0) {
                log.err("Failed to switch context for {}", .{backend});
                return null;
            }
            return prev_context;
        },
    }
}

/// Performs context switching and initialization.
/// Initializes the internal procedure table, instrumentation frontend service, registers all instruments.
pub fn makeCurrent(comptime api: anytype, params: anytype, c: ?*const anyopaque) !void {
    if (c) |context| {
        current = try frontend.getOrAddService(@ptrCast(context), common.allocator);
        const result = try state.getOrPut(common.allocator, @ptrCast(context));
        const c_state = result.value_ptr;
        const gl_backend = @unionInit(loaders.GlBackend, api.name, params);
        if (result.found_existing) {
            gl.makeProcTableCurrent(&c_state.proc_table);
            c_state.gl = gl_backend;
        } else {
            // Initialize per-context variables
            c_state.* = .{
                .events = .init(common.allocator),
                .gl = gl_backend,
            };

            if (!api.late_loaded) {
                try loaders.loadGlLib();
                api.late_loaded = true;
            }
            // Late load all GL funcitions
            if (!c_state.proc_table.init(if (builtin.os.tag == .windows) struct {
                pub fn loader(name: CString) ?*const anyopaque {
                    return api.loader.?(name) orelse api.lib.?.lookup(*const anyopaque, std.mem.span(name));
                }
            }.loader else api.loader.?)) {
                log.err("Failed to load some GL functions.", .{});
                // Only do this if logging is enabled, because it adds a few megabytes to the binary size
                if (build_options.logInterception)
                    @call(.never_inline, dumpProcTableErrors, .{c_state})
                else
                    log.debug("Build with -DlogInterception to show which ones.", .{});
            }

            gl.makeProcTableCurrent(&c_state.proc_table);

            log.debug("Initializing service {s} for context {x}", .{ current.name, @intFromPtr(context) });

            // initialize query objects
            gl.GenQueries(3, @ptrCast(&c_state.queries));

            // Check for supported features of this context
            current.support = check: {
                if (gl.GetString(gl.EXTENSIONS)) |exs| {
                    var it = std.mem.splitScalar(u8, std.mem.span(exs), ' ');
                    log.debug("Supported GL_EXTENSIONS: {s}", .{exs});
                    break :check supportCheck(&it);
                } else {
                    // getString vs getStringi
                    const ExtensionInterator = struct {
                        num: gl.int,
                        i: gl.uint,

                        fn next(self: *@This()) ?String {
                            const ex = gl.GetStringi(gl.EXTENSIONS, self.i);
                            self.i += 1;
                            log.debug("Supported {?s}", .{ex});
                            return if (ex) |e| std.mem.span(e) else null;
                        }
                    };
                    // SAFETY: assigned right after by OpenGL
                    var it = ExtensionInterator{ .num = undefined, .i = 0 };
                    gl.GetIntegerv(gl.NUM_EXTENSIONS, (&it.num)[0..1]);
                    break :check supportCheck(&it);
                }
            };

            if (c_state.max.xfb.streams == 0) {
                gl.GetIntegerv(gl.MAX_COLOR_ATTACHMENTS, @ptrCast(&c_state.max.attachments));
                gl.GetIntegerv(gl.MAX_SHADER_STORAGE_BUFFER_BINDINGS, @ptrCast(&c_state.max.buffers));
                gl.GetIntegerv(gl.MAX_TRANSFORM_FEEDBACK_BUFFERS, (&c_state.max.xfb.buffers)[0..1]);
                gl.GetIntegerv(gl.MAX_TRANSFORM_FEEDBACK_INTERLEAVED_COMPONENTS, (&c_state.max.xfb.interleaved_components)[0..1]);
                gl.GetIntegerv(gl.MAX_TRANSFORM_FEEDBACK_SEPARATE_ATTRIBS, (&c_state.max.xfb.sep_attribs)[0..1]);
                gl.GetIntegerv(gl.MAX_TRANSFORM_FEEDBACK_SEPARATE_COMPONENTS, (&c_state.max.xfb.sep_components)[0..1]);
                gl.GetIntegerv(gl.MAX_VERTEX_STREAMS, (&c_state.max.xfb.streams)[0..1]);
            }

            try contextInvalidatedEvent();
            try current.events.addListener(null, &tagEvent);

            // Register all instruments
            // TODO specify Instrument external API

            for (frontend.default_instruments.all) |instr| {
                try current.addInstrument(instr);
            }

            for (default_instrument_clients) |instr| {
                try current.addInstrumentClient(instr);
            }
        }
    } else {
        current = no_service;
        gl.makeProcTableCurrent(null);
    }
}

fn noContextError(location: std.builtin.SourceLocation) void {
    log.err("NO CONTEXT SET WHEN CALLING {s}", .{location.fn_name});
}

fn contextInvalidatedEvent() !void {
    // Send a notification to debug adapter client
    if (commands.instance) |cl| {
        try cl.sendEvent(.{ .invalidated = debug.InvalidatedEvent{ .areas = &.{.contexts}, .numContexts = frontend.servicesCount() } });
    }
}

fn deleteContext(c: *const anyopaque, api: anytype, arg: anytype) bool {
    if (frontend.getService(@ptrCast(c))) |s| {
        log.info("Deleting context {x} with service {s}", .{ @intFromPtr(c), s.name });
        if (state.getPtr(s.context)) |c_state| c_state.deinit();
        std.debug.assert(state.remove(s.context));
        std.debug.assert(frontend.removeService(@ptrCast(c)));
        // Send a notification to debug adapter client
        contextInvalidatedEvent() catch {};
    }
    return @call(.auto, api.destroy.?, arg ++ .{c});
}

pub fn deinit() void {
    // there shouldn't be any services left if the host app has called deleteContext for all contexts, but to make sure...
    frontend.deinitServices(common.allocator);
    contextInvalidatedEvent() catch {};
    var per_context_it = state.valueIterator();
    while (per_context_it.next()) |s| {
        s.deinit();
    }
    state.deinit(common.allocator);
}
//#endregion

const default_instrument_clients = blk: {
    var count = 0;
    const i_decls = std.meta.declarations(gl_instruments);
    for (i_decls) |decl| {
        const instr_def = @field(gl_instruments, decl);
        if ((@typeInfo(instr_def) != .@"struct")) {
            //probabaly not an instrument definition
            continue;
        }
        count += 1;
    }
    var instrs: [count]decls.instrumentation.InstrumentClient = undefined;
    for (i_decls, 0..) |decl, i| {
        const instr_def = @field(gl_instruments, decl);
        if ((@typeInfo(instr_def) != .@"struct")) {
            //probabaly not an instrument definition
            continue;
        }

        const wrapper = ErrorWrapper(instr_def);

        const instr = decls.instrumentation.InstrumentClient{
            .deinit = if (@hasDecl(instr_def, "deinit")) @ptrCast(&instr_def.deinit) else null,
            .onBeforeDraw = if (@hasDecl(instr_def, "onBeforeDraw")) @ptrCast(&wrapper.onBeforeDraw) else null,
            .onResult = if (@hasDecl(instr_def, "onResult")) @ptrCast(&wrapper.onResult) else null,
            .onRestore = if (@hasDecl(instr_def, "onRestore")) @ptrCast(&wrapper.onRestore) else null,
        };
        instrs[i] = instr;
    }
    break :blk instrs;
};

fn ErrorWrapper(comptime InstrumentClient: anytype) type {
    return struct {
        pub fn onBeforeDraw(service: *decls.types.Service, instrumentation: decls.instrumentation.Result) usize {
            InstrumentClient.onBeforeDraw(@ptrCast(@alignCast(service)), instrumentation) catch |err| {
                log.err("Failed onBeforeDraw callback for instrument {s}: {} at {?}", .{ @typeName(InstrumentClient), err, @errorReturnTrace() });
                return @intFromError(err);
            };
            return 0;
        }
        /// `platform` can be `PlatformParamsGL` or `PlatformParamsVK`
        pub fn onResult(
            service: *decls.types.Service,
            instrumentation: decls.instrumentation.Result,
            readbacks: *const decls.instrumentation.Readbacks,
            platform: *const decls.instrumentation.Platform,
        ) usize {
            InstrumentClient.onResult(
                @ptrCast(@alignCast(service)),
                instrumentation,
                @ptrCast(@alignCast(readbacks)),
                @ptrCast(@alignCast(platform)),
            ) catch |err| {
                log.err("Failed onResult callback for instrument {s}: {} at {?}", .{ @typeName(InstrumentClient), err, @errorReturnTrace() });
                return @intFromError(err);
            };
            return 0;
        }
        pub fn onRestore(service: *decls.types.Service, program: *frontend.Shader.Program) usize {
            InstrumentClient.onRestore(@ptrCast(@alignCast(service)), program.toOpaque()) catch |err| {
                log.err("Failed onRestore callback for instrument {s}: {} at {?}", .{ @typeName(InstrumentClient), err, @errorReturnTrace() });
                return @intFromError(err);
            };
            return 0;
        }
    };
}
