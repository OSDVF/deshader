// Copyright (C) 2025  Ondřej Sabela
//
// SPDX-License-Identifier: LicenseRef-MITNC-1.1
// Rights-Reserved: TDM reserved under EU 2019/790 Art. 4(3), subject to LICENSE
//
// This file is part of Deshader and is licensed under the
// MIT + No Capture License (MITNC-1.1). See LICENSE.md for details.

// zlinter-disable no_literal_args - this file is heavily WIP so the rules are kind of relaxed
const std = @import("std");
const builtin = @import("builtin");
const httpz = @import("httpz");
const positron = @import("positron");
const websocket = @import("websocket");

const common = @import("common");
const analyzer = @import("glsl_analyzer");
const logging = common.logging;

const build_options = @import("options");
const dap = @import("services/debug.zig");
const Frontend = @import("services/frontend.zig");
const instruments = @import("services/instruments.zig");
const storage = @import("services/storage.zig");

const String = []const u8;
const CString = [*:0]const u8;
const log_parsing = false;

/// Global Deshader user settings
pub const setting_vars = struct {
    pub var force_support: bool = false;
    pub var log_into_responses = false;
    /// Insert #pragma debug directive into each instrumented shader
    pub var pragma_debug: bool = false;
    pub var save_physically: bool = true;
    /// Are shader parts automatically merged in glShaderSource? (so they will all belong to the same tag)
    pub var single_chunk_shader: bool = true;
    pub var stack_traces: bool = false;
    /// Unpause the debugging loop after all clients disconnect
    pub var unpause_after_disconnect: bool = true;
};

pub const MutliListener = @This();

pub var instance: ?*MutliListener = null;

/// Manages network API listeners (HTTP and WebSocket)
const ArgumentsMap = common.ArgumentsMap;
const Command = struct {
    return_type: ReturnType,
    argument_count: usize,
    command: *const anyopaque,
    free: ?*const anyopaque,

    fn dispatch(
        target_command: Command,
        context: anytype,
        options: struct { command_name: String, query: String, body: String },
        handle: anytype,
    ) !void {
        const command_name = options.command_name;
        const query = options.query;
        const body = options.body;
        var echo = command_name;
        var parsed_args: ?ArgumentsMap = if (query.len > 0) try common.queryToArgsMap(common.allocator, query) else null;
        defer if (parsed_args) |*a| {
            a.deinit(common.allocator);
        };
        if (parsed_args) |a| if (a.get("seq")) |seq| {
            echo = seq;
        };

        try switch (target_command.return_type) {
            .none => switch (target_command.argument_count) {
                0 => handle(
                    context,
                    @as(*const fn () anyerror!void, @ptrCast(@alignCast(target_command.command)))(),
                    echo,
                    @ptrCast(@alignCast(target_command.free)),
                ),
                1 => handle(
                    context,
                    @as(*const fn (?ArgumentsMap) anyerror!void, @ptrCast(@alignCast(target_command.command)))(parsed_args),
                    echo,
                    @ptrCast(@alignCast(target_command.free)),
                ),
                2 => handle(
                    context,
                    @as(*const fn (?ArgumentsMap, String) anyerror!void, @ptrCast(@alignCast(target_command.command)))(parsed_args, body),
                    echo,
                    @ptrCast(@alignCast(target_command.free)),
                ),
                else => unreachable,
            },
            .string => switch (target_command.argument_count) {
                0 => handle(
                    context,
                    @as(*const fn () anyerror!String, @ptrCast(@alignCast(target_command.command)))(),
                    echo,
                    @ptrCast(@alignCast(target_command.free)),
                ),
                1 => handle(
                    context,
                    @as(*const fn (?ArgumentsMap) anyerror!String, @ptrCast(@alignCast(target_command.command)))(parsed_args),
                    echo,
                    @ptrCast(@alignCast(target_command.free)),
                ),
                2 => handle(
                    context,
                    @as(*const fn (?ArgumentsMap, String) anyerror!String, @ptrCast(@alignCast(target_command.command)))(parsed_args, body),
                    echo,
                    @ptrCast(@alignCast(target_command.free)),
                ),
                else => unreachable,
            },
            .c_string => switch (target_command.argument_count) {
                0 => handle(
                    context,
                    @as(*const fn () anyerror!CString, @ptrCast(@alignCast(target_command.command)))(),
                    echo,
                    @ptrCast(@alignCast(target_command.free)),
                ),
                1 => handle(
                    context,
                    @as(*const fn (?ArgumentsMap) anyerror!CString, @ptrCast(@alignCast(target_command.command)))(parsed_args),
                    echo,
                    @ptrCast(@alignCast(target_command.free)),
                ),
                2 => handle(
                    context,
                    @as(*const fn (?ArgumentsMap, String) anyerror!CString, @ptrCast(@alignCast(target_command.command)))(parsed_args, body),
                    echo,
                    @ptrCast(@alignCast(target_command.free)),
                ),
                else => unreachable,
            },

            .c_string_array => switch (target_command.argument_count) {
                0 => handle(
                    context,
                    @as(*const fn () anyerror![]const CString, @ptrCast(@alignCast(target_command.command)))(),
                    echo,
                    @ptrCast(@alignCast(target_command.free)),
                ),
                1 => handle(
                    context,
                    @as(*const fn (?ArgumentsMap) anyerror![]const CString, @ptrCast(@alignCast(target_command.command)))(parsed_args),
                    echo,
                    @ptrCast(@alignCast(target_command.free)),
                ),
                2 => handle(
                    context,
                    @as(*const fn (?ArgumentsMap, String) anyerror![]const CString, @ptrCast(@alignCast(target_command.command)))(parsed_args, body),
                    echo,
                    @ptrCast(@alignCast(target_command.free)),
                ),
                else => unreachable,
            },
            .string_array => switch (target_command.argument_count) {
                0 => handle(
                    context,
                    @as(*const fn () anyerror![]const String, @ptrCast(@alignCast(target_command.command)))(),
                    echo,
                    @ptrCast(@alignCast(target_command.free)),
                ),
                1 => handle(
                    context,
                    @as(*const fn (?ArgumentsMap) anyerror![]const String, @ptrCast(@alignCast(target_command.command)))(parsed_args),
                    echo,
                    @ptrCast(@alignCast(target_command.free)),
                ),
                2 => handle(
                    context,
                    @as(*const fn (?ArgumentsMap, String) anyerror![]const String, @ptrCast(@alignCast(target_command.command)))(parsed_args, body),
                    echo,
                    @ptrCast(@alignCast(target_command.free)),
                ),
                else => unreachable,
            },
            .status_code => switch (target_command.argument_count) {
                0 => handle(
                    context,
                    @as(*const fn () anyerror!std.http.Status, @ptrCast(@alignCast(target_command.command)))(),
                    echo,
                    @ptrCast(@alignCast(target_command.free)),
                ),
                1 => handle(
                    context,
                    @as(*const fn (?ArgumentsMap) anyerror!std.http.Status, @ptrCast(@alignCast(target_command.command)))(parsed_args),
                    echo,
                    @ptrCast(@alignCast(target_command.free)),
                ),
                2 => handle(
                    context,
                    @as(*const fn (?ArgumentsMap, String) anyerror!std.http.Status, @ptrCast(@alignCast(target_command.command)))(
                        parsed_args,
                        body,
                    ),
                    echo,
                    @ptrCast(@alignCast(target_command.free)),
                ),
                else => unreachable,
            },
        };
    }

    pub const ReturnType = enum {
        c_string,
        c_string_array,
        none,
        status_code,
        string,
        string_array,
    };
};

const provider = positron.Provider(handler);
pub const Config = struct {
    protocol: enum {
        http,
        websocket,
    },
    host: String,
    port: u16,
};
const json_options = std.json.Stringify.Options{ .whitespace = .minified, .emit_null_optional_fields = false };

// various command providers
http: ?*provider = null,
// TODO make this array safe with mutex
// zlinter-disable-next-line no_unsafe_undefined - private variable assigned in the `start()` function
ws: std.ArrayList(*websocket.Conn) = undefined,

ws_configs: std.ArrayList(websocket.Config) = .empty,

provide_thread: ?std.Thread = null,
websocket_thread: ?std.Thread = null,
// zlinter-disable-next-line no_unsafe_undefined - private variable assigned in the `start()` function
provider_arena: std.heap.ArenaAllocator = undefined,
secure: bool = false, //TODO use SSL
break_mutex: std.Io.Mutex = .init,
// TODO: externalize the break functionality and combine with Waiter
resend_event: bool = false,
resume_condition: std.Io.Condition = .init,
do_resume: bool = false,
paused: bool = false,

pub fn start(allocator: std.mem.Allocator, config: []const Config) !*@This() {
    const self = try allocator.create(@This());
    self.* = @This(){}; // zero out the struct
    errdefer allocator.destroy(self);
    self.ws = .empty;
    errdefer self.ws.deinit(allocator);

    var http_configs = std.ArrayList(Config).empty;
    defer http_configs.deinit(allocator);

    self.provider_arena = std.heap.ArenaAllocator.init(allocator);

    // Filter configs
    for (config) |c| {
        try switch (c.protocol) {
            .websocket => self.ws_configs.append(allocator, websocket.Config{
                .address = try allocator.dupe(u8, c.host),
                .port = c.port,
            }),
            .http => http_configs.append(allocator, c),
        };
    }

    var addr_in_use = false;
    var some_started = false;

    // WS Command Listener
    for (self.ws_configs.items) |ws_config| {
        common.log.info(
            "Starting websocket listener on {s}:{d} from {s}",
            .{ ws_config.address, ws_config.port, common.selfExePath() catch "?" },
        );
        if (!try common.isPortFree(ws_config.address, ws_config.port)) {
            addr_in_use = true;
            common.log.err("Port {d} is already in use", .{ws_config.port});
        }
        some_started = true;

        self.websocket_thread = try std.Thread.spawn(
            .{ .allocator = common.allocator },
            struct {
                fn listen(list: *MutliListener, conf: websocket.Config) void {
                    var alloc = common.initGpa();
                    defer _ = alloc.deinit();

                    var listener = websocket.Server(WSHandler).init(common.io, alloc.allocator(), conf) catch |err|
                        return common.log.err("Error while creating webscoket listener: {any}", .{err});

                    listener.listen(list) catch |err| {
                        common.log.err("Error while listening for websocket commands: {any}", .{err});
                    };
                }
            }.listen,
            .{ self, ws_config },
        );
        self.websocket_thread.?.setName(common.io, "CmdListWS") catch {};
    }

    // HTTP Command listener
    for (http_configs.items) |http_config| { // TODO select interface to run on
        common.log.info("Starting HTTP listener on {s}:{d} from {s}", .{ http_config.host, http_config.port, common.selfExePath() catch "?" });

        self.http = try provider.create(self.provider_arena.allocator(), common.io, .{ .address = .localhost(http_config.port) }, .{}, .{});
        errdefer {
            self.http.?.destroy();
            self.http = null;
        }
        some_started = true;

        self.http.?.handler.not_found_text = "Unknown command";

        self.provide_thread = try std.Thread.spawn(.{ .allocator = common.allocator }, struct {
            fn wrapper(p: *provider) void {
                p.run() catch |err| {
                    common.log.err("Error while providing HTTP commands: {any}", .{err});
                };
            }
        }.wrapper, .{self.http.?});
        self.provide_thread.?.setName(common.io, "CmdListHTTP") catch {};
    }

    if (!some_started) {
        common.log.warn("No listeners started", .{});
        if (addr_in_use) {
            return error.AddressInUse;
        }
    }

    return self;
}

pub fn stop(self: *@This()) void {
    if (self.http) |http| {
        http.destroy();
        self.provide_thread.?.join();
        self.provider_arena.deinit();
        self.provide_thread = null;
        self.http = null;
    }
    var shutdown = false;
    for (self.ws.items) |ws| {
        ws.writeText("432: Closing connection\n") catch {};
        ws.close(.{ .code = 1001, .reason = "server shutting down" }) catch {};
        if (builtin.target.os.tag == .windows or std.posix.system.fcntl(ws.stream.socket.handle, std.posix.F.GETFD, @as(usize, 0)) != -1) {
            // Close forcefully
            if (ws.stream.shutdown(common.io, .both)) {
                shutdown = true;
            } else |e| {
                common.log.err("Error while shutting down websocket: {}", .{e});
            }
        }
    }
    for (self.ws_configs.items) |c| {
        common.allocator.free(c.address);
    }
    self.ws_configs.deinit(common.allocator);
    if (self.hasClient()) {
        if (shutdown) self.websocket_thread.?.join() else self.websocket_thread.?.detach();
        self.websocket_thread = null;
        self.ws.clearAndFree(common.allocator);
    }
    self.provider_arena.deinit();
}

//
// Implement various command backends
//
const handler = struct {
    // zlinter-disable-next-line no_unsafe_undefined - assigned hopefully before use in `action()`
    var writer: httpz.Response.Writer = undefined;

    fn log(level: std.log.Level, scope: String, message: String) void {
        const result = common.allocator.print("{s} ({s}): {s}", .{ scope, @tagName(level), message }) catch return;
        defer common.allocator.free(result);
        writer.writeAll(result) catch |err| {
            var listener_was_set = false;
            if (logging.log_listener == log) {
                logging.log_listener = null;
                listener_was_set = true;
            }
            defer if (listener_was_set) {
                logging.log_listener = log;
            };
            common.log.err("Error while logging into response: {any}", .{err});
        };
    }

    pub fn handle(wrapped_handler: *provider.WrappedHandler, req: *httpz.Request, res: *httpz.Response) void {
        const dispatchable_action = wrapped_handler.provider.server._router.route(req.method, req.method_string, req.url.path, req.params);

        var executor = provider.Server.Executor{
            .index = 0,
            .req = &req,
            .res = &res,
            .handler = wrapped_handler,
            // zlinter-disable-next-line no_unsafe_undefined - assigned in the next if;
            .middlewares = undefined,
            .dispatchable_action = dispatchable_action,
        };

        _ = blk: {
            if (dispatchable_action) |da| {
                req.route_data = da.data;
                executor.middlewares = da.middlewares;

                break :blk executor.next();
            }
            req.route_data = null;
            executor.middlewares = wrapped_handler.provider.server._middlewares;

            break :blk wrapped_handler.wrapped.action(req, res);
        } catch |err| {
            res.status = 500;
            res.body = "Internal Server Error";
            std.log.warn("httpz: unhandled exception for request: {s}\nErr: {}", .{ req.url.raw, err });
        };
    }

    fn action(_: *provider, req: *httpz.Request, res: *httpz.Response) !void {
        if (setting_vars.log_into_responses) {
            writer = try res.writer();
            logging.log_listener = log;
        } else {
            logging.log_listener = null;
        }

        const command_name = req.url.raw;

        const command = commands.all_map.get(command_name) orelse {
            res.status = std.http.Status.not_found;
            res.body = res.writer.print("Command {s} does not exist", .{req.path});
        };

        const body = req.body() orelse "";

        try command.dispatch(res, .{ .command_name = command_name, .query = req.url.query, .body = body }, dispatch);
    }

    fn dispatch(res: *httpz.Response, result_or_error: anytype, command_echo: String, free: ?*const fn (@TypeOf(result_or_error)) void) !void {
        defer if (free) |f| f(result_or_error);
        if (result_or_error) |result| { //swith on result of running the command
            switch (@TypeOf(result)) {
                void => {},
                String => {
                    res.body = result;
                    res.status = std.http.Status.accepted;
                },
                []const String => {
                    res.status = std.http.Status.accepted;
                    const response_writer = try res.writer();
                    for (result) |line| {
                        try response_writer.writeAll(line);
                    }
                },
                std.http.Status => res.status = result,
                else => unreachable,
            }
        } else |err| {
            res.status = std.http.Status.internal_server_error;

            const fmt = "Error while executing command {s}: {} at\n{?}";
            const stack = if (setting_vars.stack_traces) blk: {
                const s = @errorReturnTrace();
                common.log.err(fmt, .{ command_echo, err, s });
                break :blk s;
            } else &common.null_trace;

            const result = try res.arena.print(fmt, .{ command_echo, err, stack });
            common.log.err("{s}", .{result});
            res.body = result;
        }
    }
};

const WSHandler = struct {
    conn: *websocket.Conn,
    context: *MutliListener,

    const Conn = websocket.Conn;
    const Handshake = websocket.Handshake;

    pub fn init(h: *Handshake, conn: *Conn, context: *MutliListener) !@This() {
        try context.ws.append(common.allocator, conn);
        _ = h;

        return @This(){
            .conn = conn,
            .context = context,
        };
    }

    fn writeAll(self: *@This(), opcode: websocket.OpCode, data: []const String) !void {
        var writer = self.conn.writeBuffer(common.allocator, opcode);
        defer writer.deinit();

        for (data) |line| {
            try writer.interface.writeAll(line);
        }
        try writer.interface.flush();
        try writer.send();
    }

    /// command_echo echoes either the input command or the "seq" parameter of the request. "seq" is not checked agains duplicates or anything.
    fn handleInner(self: *@This(), result_or_error: anytype, command_echo: String, free: ?*const fn (@TypeOf(result_or_error)) void) !void {
        defer if (free) |f| f(result_or_error);
        var http_code_buffer: [3]u8 = undefined;
        const accepted = "202: Accepted\n";
        if (result_or_error) |result| {
            switch (@TypeOf(result)) {
                void => {
                    try self.writeAll(.text, &.{ accepted, command_echo, "\n" });
                },
                String => {
                    try self.writeAll(
                        if (std.unicode.utf8ValidateSlice(result)) .text else .binary,
                        &.{ accepted, command_echo, "\n", result, "\n" },
                    );
                },
                CString => {
                    const s = std.mem.span(result);
                    try self.writeAll(
                        if (std.unicode.utf8ValidateSlice(s)) .text else .binary,
                        &.{ accepted, command_echo, "\n", s, "\n" },
                    );
                },
                []const CString => {
                    const flattened = try common.joinInnerZ(common.allocator, "\n", result);
                    defer common.allocator.free(flattened);
                    try self.writeAll(
                        if (std.unicode.utf8ValidateSlice(flattened)) .text else .binary,
                        &.{ accepted, command_echo, "\n", flattened, "\n" },
                    );
                },
                []const String => {
                    const flattened = try std.mem.join(common.allocator, "\n", result);
                    defer common.allocator.free(flattened);
                    try self.writeAll(
                        if (std.unicode.utf8ValidateSlice(flattened)) .text else .binary,
                        &.{ accepted, command_echo, "\n", flattened, "\n" },
                    );
                },
                std.http.Status => {
                    try self.writeAll(.text, &.{
                        try std.mem.print(&http_code_buffer, "{d}", .{@as(std.http.Status, result)}),
                        ": ",
                        @tagName(result),
                        "\n",
                        command_echo,
                        "\n",
                    });
                },
                else => unreachable,
            }
        } else |err| { // TODO there are no stack traces and must be captured a in the function above
            const text = try common.allocator.print("500: Internal Server Error\n{s}\n{} at\n{?}", .{
                command_echo,
                err,
                if (setting_vars.stack_traces) @errorReturnTrace() else &common.null_trace,
            });
            defer common.allocator.free(text);
            try self.conn.writeText(text);
        }
    }

    pub fn clientMessage(self: *@This(), message: String) !void {
        self.clientMessageImpl(message) catch |err| {
            common.log.err("Error while handling websocket command: {any}", .{err});
            common.log.debug("Message: {any}", .{message});
            const err_mess = common.allocator.print("Error: {any}\n", .{err}) catch "";
            defer if (err_mess.len > 0) common.allocator.free(err_mess);
            self.conn.writeText(err_mess) catch |er| common.log.err("Error while writing error: {any}", .{er});
            return err;
        };
    }

    fn clientMessageImpl(self: *@This(), message: String) !void {
        var iterator = std.mem.splitScalar(u8, message, 0);
        var request = iterator.first();
        if (request.len == 0 or blk: {
            if (request[request.len - 1] == '\n') {
                request = request[0 .. request.len - 1];
                if (request.len == 0) {
                    break :blk true;
                } else if (request[request.len - 1] == '\r') {
                    request = request[0 .. request.len - 1];
                }
            }
            break :blk request.len == 0;
        }) {
            try self.conn.writeText("400: Bad request\n");
        }
        const body = iterator.rest();

        var command_query = std.mem.splitScalar(u8, request, '?');
        const command_name = command_query.first();
        const query = command_query.rest();
        const query_d = try common.allocator.dupe(u8, query);
        defer common.allocator.free(query_d);

        if (commands.all_map.get(command_name)) |target_command| {
            try target_command.dispatch(self, .{ .command_name = request, .query = query_d, .body = body }, handleInner);
        } else {
            common.log.warn("Command not found: {s}", .{command_name});
            try self.conn.writeText("404: Command not found\n");
            return;
        }
    }

    pub fn clientClose(self: *@This(), _: []u8) !void {
        if (self.context.ws.items.len <= 1 and setting_vars.unpause_after_disconnect) {
            common.log.info("Unpausing shaders, because the last websocket connection was closed", .{});
            self.context.do_resume = true;
        }
    }

    pub fn close(self: *@This()) void {
        for (self.context.ws.items, 0..) |ws, i| {
            if (ws == self.conn) {
                _ = self.context.ws.swapRemove(i);
                break;
            }
        }
    }
};

fn stringToBool(val: ?String) bool {
    return val != null and (std.ascii.eqlIgnoreCase(val.?, "true") or (val.?.len == 1 and val.?[0] == '1'));
}

fn getInnerType(T: type) struct { type: type, is_optional: bool } {
    return switch (@typeInfo(T)) {
        .optional => |opt| .{ .type = opt.child, .is_optional = true },
        else => .{ .type = T, .is_optional = false },
    };
}

pub const Event = union(enum) {
    @"error",
    // zlinter-disable field_naming - these are named after the DAP spec
    breakpoint: dap.BreakpointEvent,
    close,
    connected,
    end,
    invalidated: dap.InvalidatedEvent,
    message: String,
    output,
    stop: struct {
        step: usize,
        shader: usize,
    },
    stopOnBreakpoint: struct {
        shader: usize,
    },
    stopOnDataBreakpoint: usize,
    stopOnFunction: String,
    thread: dap.ThreadEvent,

    // zlinter-enable field_naming

    pub fn jsonStringify(self: @This(), jw: anytype) !void {
        switch (self) { // do not include the event name
            inline else => |e| if (@TypeOf(e) != void) try jw.write(e),
        }
    }
};

pub fn sendEvent(self: *@This(), event: Event) !void {
    const string = try std.json.Stringify.valueAlloc(common.allocator, event, json_options);
    defer common.allocator.free(string);
    var to_remove = std.ArrayList(usize).empty;
    defer to_remove.deinit(common.allocator);
    var i: usize = self.ws.items.len;
    while (i > 0) {
        i -= 1;
        const content = try std.mem.concat(common.allocator, u8, &.{
            "600: Event\n",
            @tagName(event),
            "\n",
            string,
        });
        defer common.allocator.free(content);
        const ws = self.ws.items[i];
        common.log.debug("Command Event {s}: {s}", .{ @tagName(event), string });
        ws.writeText(content) catch |err| {
            if (err == error.NotOpenForWriting) {
                _ = self.ws.orderedRemove(i);
            } else {
                return err;
            }
        };
    }
    // TODO some HTTP way of sending events (probably persistent connection)
}

/// Suspends the thread that calls this function, but processes commands and `meantime` in the meantime.
/// Only one thread can `break` at the same time. The other will wait before the
pub fn eventBreak(self: *@This(), event: Event, meantime: anytype) !void {
    self.paused = true;
    var result: (common.types.FnErrorSet(@TypeOf(sendEvent)) || error{ResendEvent})!void = self.sendEvent(event);
    while (true) {
        self.break_mutex.lockUncancelable(common.io);
        defer self.break_mutex.unlock(common.io);
        if (self.resend_event) {
            result = error.ResendEvent;
            self.resend_event = false;
        }
        result catch { // retry sending the event
            result = self.sendEvent(event);
        };
        self.resume_condition.waitTimeout(common.io, &self.break_mutex, .{
            .duration = .{ .raw = .fromNanoseconds(700_000_000), .clock = .awake },
        }) catch |err| switch (err) {
            error.Timeout => if (self.do_resume) {
                break;
            } else {
                self.break_mutex.unlock(common.io); // a kludge to allow do_resume to be set again
                defer self.break_mutex.lockUncancelable(common.io);
                if (@TypeOf(meantime) != @TypeOf(null)) {
                    meantime();
                }
                continue;
            },
            error.Canceled => unreachable,
        };
        break;
    }
    common.log.debug("Resuming after event {s}", .{@tagName(event)});
    self.do_resume = false;
    self.paused = false;
}

/// Unpauses the thread that did `eventBreak` if any
pub fn unPause(self: *@This()) void {
    self.break_mutex.lockUncancelable(common.io);
    self.do_resume = true;
    self.resume_condition.broadcast(common.io);
    self.break_mutex.unlock(common.io);
}

pub fn hasClient(self: @This()) bool {
    return self.ws.items.len > 0;
}

/// Parse single parameter value
fn parseValue(T: type, value: ?String, allocator: std.mem.Allocator) !T {
    const inner = getInnerType(T);
    if (value) |v| {
        return switch (@typeInfo(inner.type)) {
            .bool => std.ascii.eqlIgnoreCase(v, "true") or
                std.ascii.eqlIgnoreCase(v, "on") or
                std.mem.eql(u8, v, "1"),

            .float => std.fmt.parseFloat(inner.type, v),

            .int => try std.fmt.parseInt(inner.type, v, 0),

            .array, .pointer => {
                if (log_parsing) {
                    common.log.debug("Parsing array/pointer {x}: {s}", .{ @intFromPtr(v.ptr), v });
                }
                if (std.meta.Child(inner.type) == u8) {
                    // Probably string
                    return v;
                } else {
                    return try std.json.parseFromSliceLeaky(inner.type, allocator, v, .{});
                }
            },
            .@"enum" => if (std.meta.stringToEnum(inner.type, v)) |e| e else return error.InvalidEnumValue,

            // JSON
            .@"struct" => try std.json.parseFromSliceLeaky(inner.type, allocator, v, .{ .ignore_unknown_fields = true }),
            else => @compileError("Unsupported type for command parameter " ++ @typeName(inner.type)),
        };
    } else {
        if (inner.is_optional) {
            return null;
        } else {
            common.log.err("Missing parameter of type {}", .{T});
            return error.ParameterMissing;
        }
    }
}

fn Result(T: type) type {
    return struct {
        value: T,
        arena: std.heap.ArenaAllocator,
    };
}

fn parseArgs(R: type, args: ?ArgumentsMap) !Result(R) {
    var arena = std.heap.ArenaAllocator.init(common.allocator);
    errdefer arena.deinit();
    const result_type = getInnerType(R);
    if (args) |sure_args| {
        // zlinter-disable-next-line no_unsafe_undefined - will be filled in the inline for loop
        var result_payload: result_type.type = undefined;
        if (sure_args.count() == 0) {
            if (result_type.is_optional) {
                return null;
            } else {
                return error.WrongParameters;
            }
        }
        const fields_info = @typeInfo(result_type.type).@"struct";
        inline for (fields_info.field_names, fields_info.field_types) |field_name, field_type| {
            if (log_parsing) {
                common.log.debug("Parsing field: {s}", .{field_name});
            }
            @field(result_payload, field_name) = try parseValue(field_type, sure_args.get(field_name), arena.allocator());
        }
        return .{ .value = result_payload, .arena = arena };
    } else if (result_type.is_optional) {
        return null;
    }
    return error.WrongParameters;
}

// TODO: rewrite to sysfs-like interface
/// ## Deshader Commands System
/// Defines an abstract interface for controlling Deshader externally through a network API
/// Commands are documented in [COMMANDS.md](guide/Commands.md)
pub const commands = struct {
    // zlinter-disable require_doc_comment - documented in guide/Commands.md
    /// Continues to the next breakpoint
    pub fn @"continue"(args: ?ArgumentsMap) !void {
        const in_params = try parseArgs(dap.ContinueArguments, args);
        const locator = Frontend.Running.Locator.parse(in_params.value.threadId);
        try instruments.step.@"continue"(try locator.service(), locator.stage());

        instance.?.unPause();
    }

    pub fn terminate(args: ?ArgumentsMap) !void {
        const in_params = try parseArgs(dap.TerminateRequest, args);
        if (in_params.value.restart) |r| {
            if (r) {
                try noDebug();
            }
        } else {
            try abort(); // TODO better way
        }
    }

    pub fn clearDataBreakpoints(_: ?ArgumentsMap) !void {
        Frontend.clearDataBreakpoints();
    }

    pub fn clearBreakpoints(args: ?ArgumentsMap) !void {
        if (args) |sure_args| {
            if (sure_args.get("path")) |path| {
                if (try Frontend.ServiceLocator.parse(path)) |context| {
                    if (context.resource) |r| {
                        context.service.clearBreakpoints(r) catch |err| {
                            return switch (err) {
                                storage.Error.InvalidPath => Frontend.ResourceLocator.Error.Protected, // Convert error to a more specific one
                                else => err,
                            };
                        };
                    }
                }
                return storage.Error.InvalidPath;
            } else {
                return error.ParameterMissing;
            }
        } else {
            return error.WrongParameters;
        }
    }

    pub fn completion(_: ?ArgumentsMap) !void {
        //TODO
    }

    pub fn dataBreakpointInfo(_: ?ArgumentsMap) !void {
        //TODO
    }

    pub fn abort() !void {
        std.process.abort();
    }

    pub fn clients() ![]const String {
        const c = try common.allocator.alloc(String, instance.?.ws.items.len);
        for (instance.?.ws.items, 0..) |ws, i| {
            c[i] = try common.allocator.print("{}", .{ws.address});
        }
        return c;
    }

    fn getUnsentBreakpoints(s: *const Frontend, breakpoints_to_send: *std.ArrayList(dap.Breakpoint)) !void {
        for (s.dirty_breakpoints.items) |bp| {
            if (s.Shaders.all.get(bp[0])) |stage| {
                if (stage.parts.items.len > bp[1]) {
                    const part = &stage.parts.items[bp[1]];
                    const stops = try part.possibleSteps();
                    const local_stop = stops.items(.pos)[bp[2]];
                    const dap_bp = dap.Breakpoint{
                        .id = bp[2],
                        .line = local_stop.line,
                        .column = local_stop.character,
                        .verified = true,
                        .path = try s.fullPath(common.allocator, part, false, bp[1]),
                    };
                    try breakpoints_to_send.append(common.allocator, dap_bp);
                }
            }
        }
    }

    pub fn debug(_: ?ArgumentsMap) !String {
        var breakpoints_to_send = std.ArrayList(dap.Breakpoint).empty;
        for (Frontend.allServices()) |s| {
            // TODO select service for debugging
            s.user_action = true;
            s.debugging = true;
            try getUnsentBreakpoints(s, &breakpoints_to_send);
        }
        defer {
            for (breakpoints_to_send.items) |bp| {
                common.allocator.free(bp.path);
            }
            breakpoints_to_send.deinit(common.allocator);
        }

        return std.json.Stringify.valueAlloc(common.allocator, breakpoints_to_send.items, json_options);
    }

    pub fn noDebug() !void {
        for (Frontend.allServices()) |s| {
            s.debugging = false;
            s.user_action = false;
            s.revert_requested = true;
        }
        instance.?.unPause();
    }

    pub fn evaluate(args: ?ArgumentsMap) !String {
        const in_args = try parseArgs(dap.EvaluateArguments, args);
        return std.json.Stringify.valueAlloc(common.allocator, dap.EvaluateResponse{
            .result = in_args.value.expression,
            .type = "TODO",
        }, json_options);
    }

    fn getPossibleBreakpointsAlloc(positions: []const analyzer.lsp.Position, params: dap.BreakpointLocationArguments) ![]dap.BreakpointLocation {
        var result = std.ArrayList(dap.BreakpointLocation).empty;
        errdefer result.deinit(common.allocator);
        // for (ranges) |range| {
        //     if (range.start.line < params.line) {
        //         continue;
        //     }

        //     if (params.endLine) |el| if (range.start.line > el) {
        //         break;
        //     };
        //     if (params.column == null and params.endLine == null and params.endColumn == null) {
        //         if (range.start.line > params.line) {
        //             break;
        //         }
        //     }
        //     try result.append(common.allocator, dap.BreakpointLocation{
        //         .line = range.start.line,
        //         .column = range.start.character,
        //         .endLine = range.end.line,
        //         .endColumn = range.end.character,
        //     });
        // }
        for (positions) |pos| {
            if (pos.line < params.line) {
                continue;
            }
            if (params.endLine) |el| if (pos.line > el) {
                break;
            };
            if (params.column == null and params.endLine == null and params.endColumn == null) {
                if (pos.line > params.line) {
                    break;
                }
            }
            try result.append(common.allocator, dap.BreakpointLocation{
                .line = pos.line,
                .column = pos.character,
            });
        }
        return try result.toOwnedSlice(common.allocator);
    }

    pub fn pause(args: ?ArgumentsMap) !void {
        const in_params = try parseArgs(dap.PauseArguments, args);
        const running = Frontend.Running.Locator.parse(in_params.value.threadId);
        try instruments.step.pause(try running.service(), running.stage());

        instance.?.unPause();
    }

    pub fn threadMode(args: ?ArgumentsMap) !void {
        const in_params = try parseArgs(struct { single: bool }, args);
        if (Frontend.single_thread_mode != in_params.value.single) {
            Frontend.single_thread_mode = in_params.value.single;
            for (Frontend.allServices()) |s| {
                s.invalidate();
            }
        }
    }

    pub fn possibleBreakpoints(args: ?ArgumentsMap) !String {
        //var result = std.array_list.Managed(debug.BreakpointLocation).init(common.allocator);
        const in_params = try parseArgs(dap.BreakpointLocationArguments, args);
        // bounded by source, lines and cols in params
        const positions: []const analyzer.lsp.Position = blk: {
            if (try Frontend.ServiceLocator.parse(in_params.value.path)) |context| {
                if (context.resource) |r| {
                    switch (r) {
                        .programs => |locator| {
                            const shader = try context.service.Programs.get_nested_by_locator(locator.name, locator.nested.name);
                            break :blk (try shader.possibleSteps()).items(.pos);
                        },
                        .sources => |locator| {
                            const shader = try context.service.Shaders.getStoredByLocator(locator.name);
                            break :blk (try shader.*.possibleSteps()).items(.pos);
                        },
                        else => return Frontend.ResourceLocator.Error.Protected,
                    }
                } else return storage.Error.InvalidPath;
            } else return storage.Error.InvalidPath;
        };

        const result = try getPossibleBreakpointsAlloc(positions, in_params.value);
        defer common.allocator.free(result);
        return std.json.Stringify.valueAlloc(common.allocator, dap.BreakpointLocationsResponse{
            .breakpoints = result,
        }, json_options);
    }

    pub fn getStepInTargets(_: ?ArgumentsMap) !void {
        //TODO
    }

    /// Go to next program step. Enables program stepping when needed.
    pub fn next(args: ?ArgumentsMap) !void {
        const in_params = try parseArgs(dap.NextArguments, args);
        const locator = Frontend.Running.Locator.parse(in_params.value.threadId);
        try instruments.step.advanceStepping(try locator.service(), locator.stage(), false);
        instance.?.unPause();
    }

    pub fn readMemory(_: ?ArgumentsMap) !void {
        //TODO
    }

    /// Revert all instrumentation state and restart debugging
    pub fn restart(_: ?ArgumentsMap) !void {
        for (Frontend.allServices()) |s| {
            if (s.debugging) {
                common.log.info("Restarting debugging for {s}", .{s.name});
                s.revert_requested = true;
                s.debugging = true;
            }
        }

        instance.?.unPause();
    }

    pub fn scopes(_: ?ArgumentsMap) !String {
        return common.allocator.dupe(u8, "[]"); //TODO
        //const in_params = try parseArgs(dap.ScopesArguments, args);
        //const locator = Frontend.Running.Locator.parse(in_params.value.shader);
        //const service = try locator.service();
        //const stage = service.Shaders.all.get(locator.stage()).?;
        //const program = stage.program.?;
        //const p_state = &(program.state orelse return Frontend.Error.NoInstrumentation);
        //const controls = instruments.variables.controls(&p_state.channels) orelse return Frontend.Error.NoInstrumentation;
        //const parts = in_params.value.frameId.parts();
        //if (try controls.setDump(.{ .id = @intCast(parts.first), .counter = @intCast(parts.second) }))
        //    program.state.?.dirty = true;
        //
        //service.user_action = true;
        //
        //if (instance.?.paused) instance.?.unPause();
        //// will reinstrument
        //
        //return std.json.Stringify.valueAlloc(
        //    common.allocator,
        //    try instruments.variables.scopes(&p_state.channels, common.allocator, in_params.value.frameId),
        //    json_options,
        //);
    }

    pub fn addBreakpoint(args: ?ArgumentsMap) !String {
        const in_params = try parseArgs(struct {
            path: String,
            line: usize,
            column: usize,
        }, args);
        const new = dap.SourceBreakpoint{
            .line = in_params.value.line,
            .column = in_params.value.column,
        };
        const context = try Frontend.ServiceLocator.parse(in_params.value.path) orelse return error.InvalidPath;
        const s = context.service;
        const r = context.resource orelse return error.InvalidPath;
        const result = try s.addBreakpointAlloc(r, new, common.allocator);
        defer common.allocator.free(result.path);

        return std.json.Stringify.valueAlloc(common.allocator, result, json_options);
    }

    pub fn selectThread(args: ?ArgumentsMap) !void {
        const in_params = try parseArgs(struct { shader: usize, thread: []usize, group: ?[]usize }, args);
        try Frontend.selectThread(in_params.value.shader, in_params.value.thread, in_params.value.group);
    }

    pub fn setBreakpoints(args: ?ArgumentsMap) !String {
        const in_params = try parseArgs(dap.SetBreakpointsArguments, args);
        defer in_params.arena.deinit();
        const context = try Frontend.ServiceLocator.parse(in_params.value.path) orelse return error.InvalidPath;
        const s = context.service;
        const r = context.resource orelse return error.InvalidPath;

        var result = std.ArrayList(dap.Breakpoint).empty;
        defer {
            for (result.items) |bp| {
                common.allocator.free(bp.path);
            }
            result.deinit(common.allocator);
        }
        const target = try s.getResourcesByLocator(r);
        const shader = (target.shader orelse return error.TargetNotFound).source;

        s.user_action = true;

        var remaining = std.AutoHashMapUnmanaged(usize, void){};
        defer remaining.deinit(common.allocator);
        {
            var it = shader.breakpoints.keyIterator();
            while (it.next()) |i| {
                _ = try remaining.getOrPut(common.allocator, i.*);
            }
        }
        const p_state = if (shader.stage.program) |p| if (p.state) |*st| st else null else null;

        if (in_params.value.breakpoints) |bps| {
            for (bps) |bp| {
                var bp_result = try shader.addBreakpoint(bp);
                if (bp_result.verified) {
                    if (p_state) |st| {
                        if (!remaining.remove(bp_result.id)) { // this is a new breakpoint
                            st.dirty = true;
                        }
                        st.uniforms_dirty = true;
                    }
                }
                bp_result.path = try s.fullPath(common.allocator, shader, false, target.shader.?.part);
                try result.append(common.allocator, bp_result.toDAP());
            }
            var it = remaining.keyIterator();
            while (it.next()) |i| {
                try shader.removeBreakpoint(i.*);
                if (p_state) |st| {
                    st.dirty = true;
                    st.uniforms_dirty = true; // TODO really need to do this when the shader will be reinstrumented anyways?
                }
            }
        } else {
            shader.clearBreakpoints();
            if (p_state) |st| {
                st.dirty = true;
                st.uniforms_dirty = true;
            }
        }

        return std.json.Stringify.valueAlloc(common.allocator, result.items, json_options);
    }

    pub fn setDataBreakpoint(args: ?ArgumentsMap) !String {
        const in_params = try parseArgs(dap.DataBreakpoint, args);
        const response_b = try Frontend.setDataBreakpoint(in_params.value);
        return std.json.Stringify.valueAlloc(common.allocator, response_b, json_options);
    }

    pub fn setExpression(_: ?ArgumentsMap) !void {
        //TODO
    }

    pub fn setFunctionBreakpoint(_: ?ArgumentsMap) !void {
        //TODO
    }

    pub fn setVariable(_: ?ArgumentsMap) !void {
        //TODO
    }

    pub fn stackTrace(args: ?ArgumentsMap) !String {
        // Get program and shader ref
        const in_params = try parseArgs(dap.StackTraceArguments, args);
        const trace = try instruments.stack_trace.stackTrace(common.allocator, in_params.value);
        if (instance.?.paused and trace.totalFrames == null) {
            instance.?.unPause(); // don't worry, it will pause again at the same location.
        }
        defer {
            for (trace.stackFrames) |fr| {
                common.allocator.free(fr.path);
            }
            common.allocator.free(trace.stackFrames);
        }
        return try std.json.Stringify.valueAlloc(common.allocator, trace, json_options);
    }

    pub fn stepBack(args: ?ArgumentsMap) !void {
        const in_params = try parseArgs(dap.StepBackArguments, args);
        const locator = Frontend.Running.Locator.parse(in_params.value.threadId);
        try instruments.step.advanceStepping(try locator.service(), locator.stage(), true);
        instance.?.unPause();
    }

    pub fn stepIn(args: ?ArgumentsMap) !void {
        //TODO
        return next(args);
    }

    pub fn stepOut(args: ?ArgumentsMap) !void {
        //TODO
        return next(args);
    }

    // TODO convert to a meta file
    /// The full state of the debugger
    pub fn state() !String {
        var breakpoints_to_send = std.ArrayList(dap.Breakpoint).empty;
        defer {
            for (breakpoints_to_send.items) |bp| {
                common.allocator.free(bp.path);
            }
            breakpoints_to_send.deinit(common.allocator);
        }
        var running_to_send = std.ArrayList(Frontend.Running).empty;
        var debugging = false;
        for (Frontend.allServices()) |s| {
            try getUnsentBreakpoints(s, &breakpoints_to_send);
            try s.runningShaders(common.allocator, &running_to_send);
            if (s.debugging) debugging = true;
        }
        defer {
            for (running_to_send.items) |runnning| {
                runnning.deinit(common.allocator);
            }
            running_to_send.deinit(common.allocator);
        }
        var result = std.ArrayList(u8).empty;
        errdefer result.deinit(common.allocator);
        var result_writer: std.Io.Writer.Allocating = .fromArrayList(common.allocator, &result);
        const w = &result_writer.writer;
        // Must be called instead of stringifyAlloc which would corrupt the stack (because of the array-lists being on stack)
        try std.json.Stringify.value(.{
            .breakpoints = breakpoints_to_send.items,
            .debugging = debugging,
            .paused = instance.?.paused,
            .runningShaders = running_to_send.items,
            .singletThreadMode = Frontend.single_thread_mode,
        }, json_options, w);
        return result.toOwnedSlice(common.allocator);
    }

    /// Resend the last event the backend was paused on
    pub fn resendEvent() !void {
        instance.?.resend_event = true;
    }

    pub fn runningShaders() !String {
        var threads_list = std.ArrayList(Frontend.Running).empty;
        for (Frontend.allServices()) |s| {
            try s.runningShaders(common.allocator, &threads_list);
        }
        defer {
            for (threads_list.items) |thread| {
                thread.deinit(common.allocator);
            }
            threads_list.deinit(common.allocator);
        }
        return std.json.Stringify.valueAlloc(common.allocator, threads_list.items, json_options);
    }

    pub fn variables(args: ?ArgumentsMap) !String {
        const in_params = try parseArgs(dap.VariablesArguments, args);
        const locator = Frontend.Running.Locator.parse(in_params.value.shader);
        const v = try instruments.variables.variables(common.allocator, locator, in_params.value.variablesReference);
        defer for (v) |variable| {
            common.allocator.free(variable.type.?);
        };

        if (instance.?.paused) instance.?.unPause();

        return std.json.Stringify.valueAlloc(common.allocator, v, json_options);
    }

    pub fn writeMemory(_: ?ArgumentsMap) !void {
        //TODO
    }

    const ListArgs = struct { path: String, recursive: ?bool, physical: ?bool, meta: ?bool };

    //
    // Virtual filesystem commands
    //
    /// The path must start with `/sources/` or `/programs/`
    /// path: String, recursive: bool[false]
    pub fn list(args: ?ArgumentsMap) !String {
        const in_params = try parseArgs(ListArgs, args);

        if (try Frontend.ServiceLocator.parse(in_params.value.path)) |context| {
            if (context.resource) |res| {
                const lines = try switch (res) {
                    .programs => |locator| context.service.Programs.list(
                        common.allocator,
                        locator,
                        .{
                            .recursive = in_params.value.recursive orelse false,
                            .physical = in_params.value.physical orelse true,
                            .meta = in_params.value.meta orelse false,
                            .nested_postfix = ">",
                        },
                    ), //indicate that sources under programs are "symlinks"
                    .sources => |locator| context.service.Shaders.list(
                        common.allocator,
                        locator,
                        .{
                            .recursive = in_params.value.recursive orelse false,
                            .physical = in_params.value.physical orelse true,
                            .meta = in_params.value.meta orelse false,
                        },
                    ),
                    else => return storage.Error.InvalidPath,
                };
                defer {
                    for (lines) |line| {
                        common.allocator.free(std.mem.span(line));
                    }
                    common.allocator.free(lines);
                }
                return try common.joinInnerZ(common.allocator, "\n", lines);
            } else { // listing files for this service
                // TODO recursive
                const basic_virtual = Frontend.ResourceLocator.programs_path ++ "/\n" ++
                    Frontend.ResourceLocator.sources_path ++ "/\n" ++
                    Frontend.ResourceLocator.capabilities_path ++ ".md\n"; // Only the "human-readable" MD version of the capabilities file

                return common.allocator.dupe(u8, if (in_params.value.meta) |m| if (m) basic_virtual ++
                    Frontend.ResourceLocator.capabilities_path ++ ".json\n" // also the JSON version of the capabilities file
                else basic_virtual else basic_virtual);
            }
        } else {
            Frontend.lockServices();
            var it = Frontend.serviceNames();
            const c = Frontend.servicesCount();
            var result = std.ArrayList(u8).empty;
            var i: usize = 0;
            while (it.next()) |n| {
                try result.appendSlice(common.allocator, n.*);
                try result.append(common.allocator, '/'); //Add / to the end of each line to indicate a directory
                if (i < c - 1) {
                    try result.append(common.allocator, '\n');
                }
                i += 1;
            }
            Frontend.unlockServices();
            return result.toOwnedSlice(common.allocator);
        }
    }

    pub fn mkdir(args: ?ArgumentsMap) !void {
        const in_params = try parseArgs(struct { path: String }, args);
        const locator = try Frontend.ServiceLocator.parse(in_params.value.path) orelse return Frontend.ResourceLocator.Error.Protected;
        switch (locator.resource orelse return Frontend.ResourceLocator.Error.Protected) {
            .programs => |p| {
                if (!p.nested.isRoot()) { // Nested should be "root" >= no nested
                    return storage.Error.InvalidPath;
                }
                _ = try locator.service.Programs.mkdir(p.name.taggedOrNull() orelse return Frontend.ResourceLocator.Error.Protected);
            },
            .sources => |s| {
                _ = try locator.service.Shaders.mkdir(s.name.taggedOrNull() orelse return Frontend.ResourceLocator.Error.Protected);
            },
            else => return Frontend.ResourceLocator.Error.Protected,
        }
    }

    pub fn readFile(args: ?ArgumentsMap) !CString {
        const in_params = try parseArgs(struct { path: String }, args);

        if (try Frontend.ServiceLocator.parse(in_params.value.path)) |context| {
            if (context.resource) |res| {
                switch (res) {
                    .capabilities => |fmt| return switch (fmt) {
                        inline else => |f| blk: {
                            const alt = switch (f) {
                                .md => std.fmt.alt(context.service.support, .formatMd),
                                .json => std.fmt.alt(context.service.support, .formatJson),
                            };
                            break :blk try common.allocator.printSentinel("{}", .{alt}, 0);
                        },
                    },
                    else => {
                        const shader = try context.service.getSourceByRLocator(res);
                        return if (res.isInstrumented())
                            try shader.instrumentedSource(context.service) orelse Frontend.Error.NoInstrumentation
                        else
                            try common.allocator.dupeSentinel(u8, shader.getSource() orelse "", 0);
                    },
                }
            }
        }
        return error.TargetNotFound;
    }

    const WriteArgs = struct { path: String, compile: ?bool, link: ?bool };
    pub fn saveVirtual(args: ?ArgumentsMap, content: String) !void {
        const in_params = try parseArgs(WriteArgs, args);

        const locator = try Frontend.ServiceLocator.parse(in_params.value.path) orelse return storage.Error.InvalidPath;
        try locator.service.setSourceByLocator2(
            locator.resource orelse return Frontend.ResourceLocator.Error.Protected,
            content,
            .{
                .compile = in_params.value.compile orelse true,
                .link = in_params.value.link orelse true,
            },
        );
    }

    pub fn savePhysical(args: ?ArgumentsMap, content: String) !void {
        const in_params = try parseArgs(WriteArgs, args);

        const locator = try Frontend.ServiceLocator.parse(in_params.value.path) orelse return storage.Error.InvalidPath;
        try locator.service.saveSource(
            locator.resource orelse return Frontend.ResourceLocator.Error.Protected,
            content,
            .{
                .compile = in_params.value.compile orelse true,
                .link = in_params.value.link orelse true,
            },
        );
    }

    /// Tries to save physically if `save_physically` is set to true, otherwise saves virtually
    pub fn save(args: ?ArgumentsMap, content: String) !void {
        return if (setting_vars.save_physically)
            savePhysical(args, content) catch |err| {
                if (err != error.NotPhysical) {
                    common.log.err("Encountered {} when saving to physical storage. Trying to save to virtual storage.", .{err});
                }

                try saveVirtual(args, content);
            }
        else
            saveVirtual(args, content);
    }

    /// Rename a file or directory.
    ///
    /// Sources under program directories can be renamed only by basename (no moving outside the program or between them).
    /// When untagged file is renamed, it becomes a tagged file.
    ///
    /// Returns the new full path for the file. This can be different than the `to` parameter (e.g. when renaming untagged file).
    pub fn rename(args: ?ArgumentsMap) !String {
        const in_params = try parseArgs(struct { from: String, to: String }, args);
        const to_unslash = common.noTrailingSlash(in_params.value.to);
        const basename_only = common.nullishEq(
            String,
            std.Io.Dir.path.dirname(common.noTrailingSlash(in_params.value.from)),
            std.Io.Dir.path.dirname(to_unslash),
        );

        const from = try Frontend.ServiceLocator.parse(in_params.value.from) orelse return error.InvalidPath;
        const from_res = from.resource orelse return error.InvalidPath;
        const from_untagged = basename_only and !from_res.isTagged();

        const to = if (from_untagged) blk: {
            var tagged = from;
            tagged.resource = try tagged.resource.?.toTagged(common.allocator, std.Io.Dir.path.basename(to_unslash));
            break :blk tagged;
        } else try Frontend.ServiceLocator.parse(in_params.value.to) orelse return error.InvalidPath;
        defer if (from_untagged) switch (to.resource.?) {
            .programs => |p| common.allocator.free(p.full_path),
            else => {},
        };

        const to_res = to.resource orelse return error.InvalidPath;
        if (from.service != to.service) {
            return error.ContextMismatch;
        } else if (@backingInt(from_res) != @backingInt(to_res)) { //Compare tags
            return error.TypeMismatch;
        }
        switch (from_res) {
            .sources => |source| {
                _ = try from.service.Shaders.renameByLocator(source.name, to_res.sources.name.taggedOrNull() orelse
                    return Frontend.ResourceLocator.Error.Protected);
            },
            .programs => |program| {
                const p = program.name.file() orelse return Frontend.ResourceLocator.Error.Protected;
                if (program.nested.isRoot()) {
                    _ = try from.service.Programs.renameByLocator(p, to_res.programs.name.taggedOrNull() orelse
                        return Frontend.ResourceLocator.Error.Protected);
                } else {
                    if (basename_only) {
                        const s = try from.service.Programs.get_nested_by_locator(p, program.nested.name);
                        const name = to_res.programs.nested.name.taggedOrNull() orelse return Frontend.ResourceLocator.Error.Protected;
                        if (s.tag) |t| {
                            try t.rename(name);
                        } else {
                            _ = try from.service.Shaders.assignTagTo(s, name, .@"error");
                        }
                    } else {
                        return error.TypeMismatch;
                    }
                }
            },
            else => return Frontend.ResourceLocator.Error.Protected,
        }
        return common.allocator.print("{}", .{to});
    }

    // Remove a tag record of a file or a directory
    pub fn untag(args: ?ArgumentsMap) !void {
        const in_params = try parseArgs(struct { path: String }, args);
        const locator = try Frontend.ServiceLocator.parse(in_params.value.path) orelse return error.InvalidPath;
        try locator.service.untag(locator.resource orelse return error.InvalidPath);
    }

    const StatRequest = struct {
        path: String,
    };

    pub fn stat(args: ?ArgumentsMap) !String {
        const in_params = try parseArgs(StatRequest, args);

        // TODO: supress the long stack trace when targeting invalid path?
        const context = try Frontend.ServiceLocator.parse(in_params.value.path);
        const now = common.milliTimestamp();
        // Used for root
        const virtual = storage.StatPayload{
            .type = @backingInt(storage.FileType.directory),
            .accessed = now,
            .created = 0,
            .modified = now,
            .size = 0,
        };
        return std.json.Stringify.valueAlloc(common.allocator, if (context) |c|
            if (c.resource) |locator|
                try c.service.stat(locator)
            else
                virtual
        else
            virtual, json_options);
    }

    /// Returns the currently set breakpoints
    /// ### Arguments (not required)
    /// `path`: String
    pub fn listBreakpoints(args: ?ArgumentsMap) ![]const String {
        var result = std.ArrayList(String).empty;
        errdefer result.deinit(common.allocator);
        if (args) |sure_args| {
            if (sure_args.get("path")) |path| {
                const context = try Frontend.ServiceLocator.parse(path) orelse return error.InvalidPath;
                const s = context.service;
                const locator = context.resource orelse return error.InvalidPath;
                const shader = ((try s.getResourcesByLocator(locator)).shader orelse return error.TargetNotFound).source;
                const steps = try shader.*.possibleSteps();
                const steps_pos = steps.items(.pos);
                var it = shader.*.breakpoints.keyIterator();
                while (it.next()) |bp| {
                    try result.append(common.allocator, try common.allocator.print("{d},{d}", .{ steps_pos[bp.*].line, steps_pos[bp.*].character }));
                }
                return result.toOwnedSlice(common.allocator);
            }
        }
        // From all files
        for (Frontend.allServices()) |s| {
            var it = s.Shaders.all.valueIterator();
            while (it.next()) |stage| {
                for (stage.*.parts.items) |*part| {
                    var it2 = part.breakpoints.keyIterator();
                    const steps = try part.possibleSteps();
                    while (it2.next()) |bp| {
                        const pos = steps.items(.pos)[bp.*];
                        try result.append(common.allocator, try common.allocator.print("{d},{d}", .{ pos.line, pos.character }));
                    }
                }
            }
        }
        return result.toOwnedSlice(common.allocator);
    }

    var help_out: [
        blk: { // Compute the number of functions
            var count = 0;
            for (@typeInfo(commands).@"struct".decl_names) |decl_name| {
                const decl = @field(commands, decl_name);
                if (@typeInfo(@TypeOf(decl)) == .@"fn") {
                    count += 1;
                }
            }
            break :blk count;
        }
    ]String = undefined;
    pub fn help() ![]const String {
        var i: usize = 0;
        inline for (@typeInfo(commands).@"struct".decl_names) |decl_name| {
            const decl = @field(commands, decl_name);
            if (@typeInfo(@TypeOf(decl)) == .@"fn") {
                defer i += 1;
                help_out[i] = decl_name;
            }
        }
        return &help_out;
    }

    pub fn settings(args: ?ArgumentsMap) (error{ UnknownSettingName, OutOfMemory } || std.fmt.ParseIntError)![]const String {
        const settings_decls = @typeInfo(setting_vars).@"struct".decl_names;
        if (args == null) {
            var values = try common.allocator.alloc(String, settings_decls.len);
            inline for (settings_decls, 0..) |decl, i| {
                values[i] = try std.json.Stringify.valueAlloc(common.allocator, @field(setting_vars, decl), json_options);
            }
            return values;
        }
        var iter = args.?.keyIterator();
        var results = std.ArrayList(String).empty;
        errdefer results.deinit(common.allocator);
        // For each setting name in the request
        while (iter.next()) |key| {
            const value = args.?.get(key.*);

            try struct {
                fn setBool(comptime name: String, target_val: ?String) void {
                    const b_val = stringToBool(target_val);
                    if (std.mem.eql(u8, name, "force_support")) {
                        for (Frontend.allServices()) |s| {
                            s.setForceSupport(b_val);
                        }
                    }
                    @field(setting_vars, name) = b_val;
                }

                fn setInt(comptime name: String, T: type, target_val: ?String) !void {
                    @field(setting_vars, name) = try std.fmt.parseInt(T, target_val orelse "", 0);
                }

                fn settingNameMatches(comptime decl: String, name: String) bool {
                    var i: usize = 0;
                    var j: usize = 0;
                    while (true) {
                        while (i < decl.len and decl[i] == '_') i += 1;
                        while (j < name.len and name[j] == '_') j += 1;
                        if (i == decl.len or j == name.len) return i == decl.len and j == name.len;
                        if (std.ascii.toLower(decl[i]) != std.ascii.toLower(name[j])) return false;
                        i += 1;
                        j += 1;
                    }
                }

                fn setAny(name: String, target_val: ?String) !void {
                    // switch on setting name
                    inline for (settings_decls) |decl| {
                        if (settingNameMatches(decl, name)) {
                            const field = @field(setting_vars, decl);
                            switch (@TypeOf(field)) {
                                bool => return setBool(decl, target_val),
                                u16 => return setInt(decl.name, u16, target_val),
                                else => |t| common.log.err("Unknown setting datatype: {}", .{t}),
                            }
                        }
                    }
                    common.log.err("Unknown setting name: {s}", .{name});
                    return error.UnknownSettingName;
                }
            }.setAny(key.*, value);
            try results.append(common.allocator, try common.allocator.print("{s} = {?s}", .{ key.*, value }));
        }
        return results.toOwnedSlice(common.allocator);
    }

    pub fn version() !String {
        return build_options.version;
    }

    const all_map = blk: {
        const decls = @typeInfo(commands).@"struct".decl_names;
        var command_array: [decls.len]struct { String, Command } = undefined;
        for (decls, 0..) |function, i| {
            const command = @field(commands, function);
            const ReturnTypeInfo = @typeInfo(@TypeOf(command)).@"fn".return_type.?;
            const error_union = @typeInfo(ReturnTypeInfo).error_union;
            command_array[i] = .{ function, Command{
                .return_type = switch (error_union.payload) {
                    void => Command.ReturnType.none,
                    String => Command.ReturnType.string,
                    CString => Command.ReturnType.c_string,
                    []const String => Command.ReturnType.string_array,
                    []const CString => Command.ReturnType.c_string_array,
                    std.http.Status => Command.ReturnType.status_code,
                    else => @compileError("Command " ++ function ++
                        " has invalid return type. Only void, string, string array, string set, and http status code are available."),
                },
                .argument_count = @typeInfo(@TypeOf(command)).@"fn".param_types.len,
                .command = &command,
                .free = if (@hasDecl(free_funcs, function)) &@field(free_funcs, function) else null,
            } };
        }
        const map = std.StaticStringMap(@TypeOf(command_array[0][1])).initComptime(command_array);
        break :blk map;
    };
};
const free_funcs = struct {
    // zlinter-disable no_unused
    fn stringArray(result: anyerror![]const String) void {
        const r = result catch return;
        for (r) |line| {
            common.allocator.free(line);
        }
        common.allocator.free(r);
    }

    fn stringReturning(result: anyerror!String) void {
        const r = result catch return;
        common.allocator.free(r);
    }

    fn readFile(result: anyerror!CString) void {
        const r = result catch return;
        common.allocator.free(std.mem.span(r)[0.. :0]);
    }

    const addBreakpoint = stringReturning;
    const list = stringReturning;
    const setBreakpoints = stringReturning;
    const stat = stringReturning;
    const state = stringReturning;
    //const completion = stringReturning;
    const clients = stringArray;
    const debug = stringReturning;
    const dataBreakpointInfo = stringReturning;
    const evaluate = stringReturning;
    const possibleBreakpoints = stringReturning;
    const getStepInTargets = stringReturning;
    const readMemory = stringReturning;
    const rename = stringReturning;
    const runningShaders = stringReturning;
    const scopes = stringReturning;
    const setDataBreakpoint = stringReturning;
    // const setExpression = stringReturning;
    //const setFunctionBreakpoint = stringReturning;
    //const setVariable = stringReturning;
    const stackTrace = stringReturning;
    const settings = stringArray;
    //const stepIn = stringReturning;
    //const stepOut = stringReturning;
    const variables = stringReturning;
    // const writeMemory = stringReturning;
};
