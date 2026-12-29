// Copyright (C) 2025  Ondřej Sabela
//
// SPDX-License-Identifier: LicenseRef-MITNC-1.1
// Rights-Reserved: TDM reserved under EU 2019/790 Art. 4(3), subject to LICENSE
//
// This file is part of Deshader and is licensed under the
// MIT + No Capture License (MITNC-1.1). See LICENSE.md for details.

//! This module provides the editor server and the editor window
//! Injects current Deshader settings into the editor extension

const std = @import("std");
const builtin = @import("builtin");
const positron = @import("positron");
const httpz = @import("httpz");
const common = @import("common");
const build_options = @import("options");
const extended_wv = @import("extended_wv.zig");

const log = std.log.scoped(.GUI);

const C = @import("c_launcher");

const String = []const u8;
const ZString = [:0]const u8;

pub fn getProductJson(allocator: std.mem.Allocator, https: bool, srv_authority: String, comm_url: ?String) !String {
    const comm_uri: ?std.Uri = if (comm_url) |h| try std.Uri.parse(h) else null;
    // TODO probe the https://open-vsx.org and do not use it if not available (vscode would not even work without the gallery)
    const comm_authority = if (comm_uri) |u| authority: {
        var aw: std.Io.Writer.Allocating = .init(allocator);
        defer aw.deinit();
        if (u.host) |h| try h.formatHost(&aw.writer);
        if (u.port) |port| try aw.writer.print(":{d}", .{port});
        break :authority try aw.toOwnedSlice();
    } else null;
    defer if (comm_authority) |a| allocator.free(a);

    const name = if (comm_authority) |c| try std.fmt.allocPrint(allocator, "Deshader {s}", .{c}) else null;
    defer if (name) |n| allocator.free(n);

    return try std.json.Stringify.valueAlloc(allocator, .{
        .productConfiguration = .{
            .nameShort = "Deshader Editor",
            .nameLong = "Deshader Integrated Editor",
            .applicationName = "deshader-editor",
            .dataFolderName = ".deshader-editor",
            .version = "1.91.1",
            .extensionsGallery = .{
                .serviceUrl = "https://open-vsx.org/vscode/gallery",
                .itemUrl = "https://open-vsx.org/vscode/item",
                .resourceUrlTemplate = "https://openvsxorg.blob.core.windows.net/resources/{publisher}/{name}/{version}/{path}",
            },
            .extensionEnabledApiProposals = .{
                .@"osdvf.deshader" = .{ "fileSearchProvider", "textSearchProvider", "resolvers", "contribViewsRemote" },
            },
        },
        .folderUri = if (comm_uri) |u|
            .{
                .scheme = if (std.ascii.eqlIgnoreCase(u.scheme, "ws"))
                    "deshaderws"
                else if (std.ascii.eqlIgnoreCase(u.scheme, "wss"))
                    "deshaderwss"
                else if (std.ascii.eqlIgnoreCase(u.scheme, "http"))
                    "deshader"
                else if (std.ascii.eqlIgnoreCase(u.scheme, "https"))
                    "deshaders"
                else
                    u.scheme,
                .authority = comm_authority.?,
                .path = "/",
                .name = name.?,
            }
        else
            null,
        .additionalBuiltinExtensions = .{ .{
            .scheme = if (https) "https" else "http",
            .authority = srv_authority,
            .path = "/deshader-vscode",
        }, .{
            .scheme = if (https) "https" else "http",
            .authority = srv_authority,
            .path = "/glsl-language-support",
        } },
    }, .{ .whitespace = .minified, .emit_null_optional_fields = false });
}

/// Inserts correct authorities into product.json
fn productJsonHandler(_: *Provider.WrappedHandler, req: *httpz.Request, res: *httpz.Response) !void {
    const commands_url: [*:0]const u8 = @ptrCast(@alignCast(req.route_data));
    // Generate product.json according to current settings
    const srv_authority = req.header("Host") orelse "127.0.0.1:" ++ common.default_editor_port;
    const product_config = try getProductJson(res.arena, false, srv_authority, if (commands_url[0] != 0)
        std.mem.span(commands_url)
    else
        null);
    res.header("Content-Type", "application/json");
    res.header("Cache-Control", "max-age=1800, public");
    res.body = product_config;
}

var provide_thread: ?std.Thread = null;

fn resolveMime(path: String) String {
    const lastDot = std.mem.lastIndexOf(u8, path, &[_]u8{@as(u8, '.')});
    const fileExt = if (lastDot != null) path[lastDot.? + 1 ..] else "";
    const case = std.meta.stringToEnum(enum { html, htm, js, map, ts, css, json, other }, fileExt) orelse .other;
    return switch (case) {
        .html, .htm => "text/html",
        .js, .ts => "text/javascript",
        .map => "application/json",
        .css => "text/css",
        .other => "text/plain",
        .json => "application/json",
    };
}

fn decompress(allocator: std.mem.Allocator, comptime file: String, dll_path: String, compressed_or_content: anytype) ![]u8 {
    const max_file_size = 20 * 1024 * 1024;
    const f_address = file[build_options.editor_dir.len..];
    _ = dll_path;
    if (builtin.optimize == .debug) {
        var handle = try std.Io.Dir.cwd().openFile(common.io, build_options.editor_dir_absolute ++ f_address, .{});
        defer handle.close(common.io);
        var buf: [4096]u8 = undefined;
        var reader_wrap = handle.reader(common.io, &buf);
        return try reader_wrap.interface.allocRemaining(allocator, .limited(max_file_size));
    } else {
        var reader: std.Io.Reader = .fixed(compressed_or_content);
        var window: [std.compress.flate.max_window_len]u8 = undefined;
        var decompressor = std.compress.flate.Decompress.init(&reader, .zlib, &window);
        return try decompressor.reader.allocRemaining(allocator, .limited(max_file_size));
    }
}

const Handler = struct {
    fn additionalHandler(_: *positron.Provider(@This()), req: *httpz.Request, res: *httpz.Response) void {
        if (std.ascii.findIgnoreCase(req.url.path, "deshader-vscode/dist") != null) {
            res.header("Cache-Control", "max-age=0, public");
        } else res.header("Cache-Control", "max-age=1800, public");
    }

    fn addDeflateHeaders(_: *positron.Provider(@This()), _: *httpz.Request, res: *httpz.Response) void {
        res.header("Content-Encoding", "deflate");
    }
};

const Provider = positron.Provider(Handler);

const ext_js_address = "/deshader-vscode/dist/extension.js";
// basicaly a HTTP server
pub fn createEditorProvider(port: u16, options: struct { commands_uri: ?String, lsp_host: ?String }) !*Provider {
    const commands_uri = options.commands_uri;
    const lsp_host = options.lsp_host;
    var provider = try Provider.create(common.allocator, common.io, .{ .address = .localhost(port) }, .{}, .{});
    const allocator = provider.arena.allocator();
    provider.server.handler.allowed_origins = std.BufSet.init(common.allocator);

    // zwanzig false positive (store-violations-engine): `BufSet.insert`
    // duplicates the string into its own allocator (common.allocator), so
    // `concatOrigin` (provider arena) can be freed without dangling the set.
    // zwanzig-disable: store-violations-engine
    inline for (.{ "localhost", "127.0.0.1" }) |origin| {
        const concatOrigin = try std.fmt.allocPrint(
            allocator,
            "http://{s}:{d}",
            .{ origin, port },
        );
        defer allocator.free(concatOrigin);
        try provider.server.handler.allowed_origins.?.insert(concatOrigin);
    }
    try provider.router.tryGet("/deshader-vscode/*", Provider.DirContext.handle, .{ .data = provider.dir });
    // zwanzig-enable: store-violations-engine

    const dll_path = if (builtin.optimize == .debug) try resolveSelfDllTarget(allocator) else "";

    defer if (builtin.optimize == .debug) allocator.free(dll_path);
    if (builtin.optimize == .debug) {
        // Let the provider read the files at runtime in debug mode
        const editor_dir_path = build_options.editor_dir_absolute;
        try provider.dir.embedded.append(allocator, .{ .address = "/", .path = editor_dir_path, .resolveMime = &resolveMime });
    }
    inline for (build_options.files) |file| {
        @setEvalBranchQuota(5000);
        const lastDot = comptime std.mem.lastIndexOfScalar(u8, file, '.');
        const fileExt = if (lastDot != null) file[lastDot.? + 1 ..] else "";
        const mime_type = resolveMime(file);

        if (builtin.optimize != .debug and
            comptime (std.ascii.findIgnoreCase(fileExt, "map") != null or std.ascii.findIgnoreCase(fileExt, "ts") != null))
        {
            comptime continue; // Do not include sourcemaps in release builds
        }

        const f_address = file[build_options.editor_dir.len..];
        // assume all paths start with `build_options.editor_dir`
        const compressed_or_content = if (builtin.optimize != .debug) @embedFile(file);
        if (std.ascii.eqlIgnoreCase(f_address, ext_js_address)) {
            const decompressed_data = try decompress(allocator, file, dll_path, compressed_or_content);
            defer allocator.free(decompressed_data);
            // Inject editor config into Deshader extension
            // Construct editor base url and config JSON
            if (lsp_host != null or commands_uri != null) {
                const json = try std.json.Stringify.valueAlloc(allocator, .{
                    .commands = commands_uri,
                    .lsp = lsp_host,
                }, .{});

                defer allocator.free(json);
                const editor_config = try std.fmt.allocPrint(allocator,
                    \\{s}
                    \\globalThis.deshader={s}
                ++ "", .{ decompressed_data, json });
                _ = try provider.addContentNoAlloc(f_address, mime_type, editor_config);
            } else if (builtin.optimize != .debug) {
                const context = try provider.addContentNoAlloc(f_address, mime_type, compressed_or_content);
                context.additional_handler = &Handler.addDeflateHeaders;
            }
        } else if (builtin.optimize != .debug) {
            const context = try provider.addContentNoAlloc(f_address, mime_type, compressed_or_content);
            context.additional_handler = &Handler.addDeflateHeaders;
        }
    }

    const comm: [*:0]u8 = (try allocator.dupeSentinel(u8, commands_uri orelse "", 0)).ptr;
    try provider.router.tryGet("/product.json", productJsonHandler, .{ .data = comm });

    inline for (
        .{
            .{ "/run", run },
            .{ "/browseFile", browseFile },
            .{ "/browseDirectory", browseDirectory },
            .{ "/isRunning", isRunning },
            .{ "/terminate", terminate },
        },
    ) |command| {
        try provider.router.tryGet(command[0], command[1], .{});
    }

    provide_thread = try std.Thread.spawn(.{}, Provider.run, .{provider});
    provide_thread.?.setName(common.io, "GUIServer") catch {};
    return provider;
}

pub const EditorProviderError = error{ AlreadyRunning, NotRunning };

pub var global_provider: ?*Provider = null;
// zlinter-disable-next-line no_unsafe_undefined - assigned by the serverStart function
var base_url: ZString = undefined;
pub fn serverStart(port: u16, options: struct { commands_url: ?String, lsp_host: ?String }) !void {
    if (global_provider != null) {
        log.err("GUI server already running on port {?d}", .{switch (global_provider.?.server.config.address) {
            .ip => |ip| ip.getPort(),
            .unix => null,
        }});
        return error.AlreadyRunning;
    }
    global_provider = try createEditorProvider(port, .{ .commands_uri = options.commands_url, .lsp_host = options.lsp_host });
    errdefer {
        global_provider.?.destroy();
        global_provider = null;
    }
}

pub fn serverStop() EditorProviderError!void {
    if (global_provider) |p| {
        p.destroy();
        provide_thread.?.join();
        common.allocator.destroy(p);
        global_provider = null;
    } else {
        log.err("GUI server not running", .{});
        return error.NotRunning;
    }
}

pub fn serverJoin() EditorProviderError!void {
    if (provide_thread) |p| {
        p.join();
    } else {
        log.err("GUI server not running", .{});
        return error.NotRunning;
    }
}

// GUI Window runs in a separate process on unices, or in a thread on Windows
pub var gui_process: if (builtin.os.tag == .windows) ?std.Thread else ?std.process.Child = null;
var gui_mutex: std.Io.Mutex = .init;
var gui_shutdown: std.Io.Condition = .init;
var state = extended_wv.State{
    // zlinter-disable-next-line no_unsafe_undefined - assigned by the GUI process
    .view = undefined,
};

pub const DESHADER_GUI_URL = common.env_prefix ++ "GUI_URL";

/// Spawns a new thread that runs the editor
/// This function will block until the editor is ready to be used
pub fn editorShow(port: u16, options: struct { commands_host: ?String, lsp_host: ?String }) !void {
    if (!build_options.editor) {
        log.err("GUI not embedded in this Deshader Launcher distribution. Cannot show it.", .{});
        return error.GuiNotEmbedded;
    }

    if (global_provider == null) {
        try serverStart(port, .{ .commands_url = options.commands_host, .lsp_host = options.lsp_host });
    }
    if (gui_process != null or common.env.get(DESHADER_GUI_URL) != null) {
        log.err("GUI already running", .{});
        return error.AlreadyRunning;
    }

    base_url = (try global_provider.?.getUriAlloc("/index.html")).?;
    log.info("GUI URL: {s}", .{base_url});

    if (builtin.os.tag == .windows) {
        // On Windows, the GUI runs in a separate thread
        gui_process = try std.Thread.spawn(.{ .allocator = common.allocator }, guiProcess, .{ base_url, "Deshader Editor" });
        gui_process.?.setName(common.io, "GUI") catch {};
        gui_process.?.detach();
    } else {
        // On Unix, the GUI runs in a separate process
        const exe_or_dll_path = try common.selfExePath();
        // Duplicate the current process and set env vars to indicate that the child should act as the Editor Window
        // the "editor" parameter is really ignored but it is here for reference to be found easily in process list
        common.env.set(DESHADER_GUI_URL, base_url);

        gui_process = try std.process.spawn(common.io, .{
            .argv = &.{ exe_or_dll_path, "editor" },
            .environ_map = common.env.getMap(),
            .stdin = .close,
            .stdout = .inherit,
            .stderr = .inherit,
            .expand_arg0 = .no_expand,
        });
        common.env.remove(DESHADER_GUI_URL);

        // Watch the child process and inform about its end
        const watcher = try std.Thread.spawn(.{ .allocator = common.allocator }, struct {
            fn watch() !void {
                if (builtin.os.tag == .windows) {
                    _ = try gui_process.?.wait(common.io);
                } else {
                    if (common.process.wailNoFailReport(common.io, &gui_process.?)) |term| {
                        if (term == .exited and term.exited == 0) {
                            if (global_provider) |gp| {
                                gp.arena.deinit();
                            }
                        }
                    }
                }
                gui_process = null;
            }
        }.watch, .{});
        watcher.setName(common.io, "EditorWatch") catch {};
        watcher.detach();
    }
}

pub fn editorTerminate() !void {
    if (gui_process) |*p| {
        if (builtin.os.tag == .windows) {
            state.view.terminate();
        } else {
            try std.posix.kill(p.id.?, std.posix.SIG.TERM);
        }
        log.debug("Editor terminated", .{});
    } else {
        log.err("Editor not running", .{});
        return error.NotRunning;
    }
}

pub fn editorWait() !void {
    if (gui_process) |*p| {
        if (builtin.os.tag == .windows) {
            gui_mutex.lockUncancelable(common.io);
            gui_shutdown.wait(common.io, &gui_mutex) catch |err| switch (err) {
                error.Canceled => unreachable,
            };
            gui_mutex.unlock(common.io);
        } else {
            _ = common.process.wailNoFailReport(common.io, p);
        }
    } else {
        log.err("Editor not running", .{});
        return error.NotRunning;
    }
}

//
// The following code should exist only in the GUI subprocess
//
pub fn guiProcess(url: String, title: ZString) !void {
    if (builtin.os.tag == .linux) {
        try common.env.appendList(common.env_prefix ++ "IGNORE_PROCESS", "zenity:WebKitWebProcess");
    }

    const deshader = "deshader";
    const window = if (builtin.os.tag == .linux) create: {
        _ = C.gtk_init_check(null, null);
        C.g_set_prgname(deshader);
        // Application name must be set before the window is created to be accepted by the window manager (and to assign the icon)
        C.g_set_application_name(title);
        C.gtk_window_set_default_icon_name(deshader);
        const w = C.gtk_window_new(C.GTK_WINDOW_TOPLEVEL);
        C.gtk_window_set_icon_name(@ptrCast(w), deshader);
        C.gtk_window_set_wmclass(@ptrCast(w), deshader, title);
        break :create w;
    } else null;

    state = .{
        .view = try positron.View.create((@import("builtin").optimize == .debug), window),
    };
    defer state.view.destroy();

    const titleZ = try common.allocator.dupeSentinel(u8, title, 0);
    defer common.allocator.free(titleZ);
    state.view.setTitle(titleZ);
    state.view.setSize(800, 600, .none);
    const exe = try resolveSelfDllTarget(common.allocator);
    defer common.allocator.free(exe);

    if (builtin.os.tag != .linux) {
        const icon = try std.fs.path.joinZ(common.allocator, &.{ std.fs.path.dirname(exe) orelse ".", deshader ++ ".ico" });
        defer common.allocator.free(icon);
        if (std.Io.Dir.cwd().access(common.io, icon, .{})) {
            state.view.setIcon(icon);
        } else |_| {
            // icon vanished between check and use; nothing to set
        }
    }

    state.injectFunctions();

    // Inform the deshader-editor VSCode extension that it is running inside embdedded editor
    const urlZ = try common.allocator.dupeSentinel(u8, url, 0);
    defer common.allocator.free(urlZ);
    state.view.navigate(urlZ);
    state.view.run();
    gui_mutex.lockUncancelable(common.io);
    gui_shutdown.signal(common.io);
    if (builtin.os.tag == .windows) {
        gui_process = null;
    }
    gui_mutex.unlock(common.io);
}

fn resolveSelfDllTarget(allocator: std.mem.Allocator) !String {
    const self = try common.selfDllPathAlloc(allocator, "");
    if (builtin.os.tag == .windows) { // On windows, deshader may be symlinked
        defer common.allocator.free(self);
        const f = try std.Io.Dir.cwd().openFile(common.io, self, .{});
        defer f.close(common.io);
        return common.readLinkAbsolute(common.allocator, self) catch try common.allocator.dupe(u8, self);
    }
    return self;
}

//
// RPC handlers
// Used to reply to request from the extension inside Deshader Editor
//

fn browseDirectory(_: *Provider.WrappedHandler, _: *httpz.Request, res: *httpz.Response) !void {
    if (extended_wv.browseDirectory(&state, "")) |result| {
        defer std.heap.c_allocator.free(result);
        res.body = try std.json.Stringify.valueAlloc(res.arena, result, .{});
    }
}

fn browseFile(_: *Provider.WrappedHandler, _: *httpz.Request, res: *httpz.Response) !void {
    if (extended_wv.browseFile(&state, "")) |result| {
        defer std.heap.c_allocator.free(result);
        res.body = try std.json.Stringify.valueAlloc(res.arena, result, .{});
    }
}

fn isRunning(_: *Provider.WrappedHandler, _: *httpz.Request, res: *httpz.Response) !void {
    res.body = if (state.running) "true" else "false";
}

fn run(handler: *Provider.WrappedHandler, req: *httpz.Request, res: *httpz.Response) !void {
    var args = try common.argsFromFullCommand(res.arena, req.url.path);
    defer if (args) |*a| a.deinit(res.arena);
    if (state.running) {
        return reject(res, "Multiple subprocesses are not supported");
    }
    if (args) |a| {
        const argv = std.json.parseFromSlice([]String, res.arena, a.get("argv").?, .{}) catch |e| return reject(res, e);
        defer argv.deinit();
        const env = if (a.get("env")) |e|
            std.json.parseFromSlice(std.json.ArrayHashMap(String), res.arena, e, .{}) catch |er| return reject(res, er)
        else
            null;
        defer if (env) |e| e.deinit();
        var sanitized_env = if (env) |e| e.value else std.json.ArrayHashMap(String){};
        try sanitized_env.map.put(res.arena, common.env_prefix ++ "GUI", "false"); // To not run multiple GUIs
        if (!common.nullOrEmpty(common.env.get(common.env_prefix ++ "LSP"))) {
            try sanitized_env.map.put(res.arena, common.env_prefix ++ "LSP", ""); // To not run multiple LSPs
        }

        state.run(argv.value, a.get("directory") orelse "", sanitized_env) catch |er| return reject(res, er);
        var w = res.writer();
        try w.print("{?}", .{state.target.id});
        // Because the subprocess inherited the socket, we need to close it here
        if (handler.provider().server._listener) |socket| {
            if (std.c.shutdown(socket, std.posix.SHUT.RDWR) != 0) {
                const errno_val = std.posix.errno(-1);
                log.err("Failed to shutdown socket: {}", .{errno_val});
                return reject(res, @tagName(errno_val));
            }
        }
    }
}

fn terminate(_: *Provider.WrappedHandler, _: *httpz.Request, _: *httpz.Response) !void {
    state.terminateTarget();
}

fn reject(res: *httpz.Response, err: anytype) !void {
    res.header("Content-Type", "text/plain");
    res.status = @backingInt(std.http.Status.bad_request);

    var w = res.writer();
    if (@typeInfo(@TypeOf(err)) == .error_set) {
        try w.print("Error: {}", .{err});
    } else {
        try w.writeAll(err);
    }
}
