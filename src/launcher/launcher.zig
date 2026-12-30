// Copyright (C) 2025  Ondřej Sabela
//
// SPDX-License-Identifier: LicenseRef-MITNC-1.1
// Rights-Reserved: TDM reserved under EU 2019/790 Art. 4(3), subject to LICENSE
//
// This file is part of Deshader and is licensed under the
// MIT + No Capture License (MITNC-1.1). See LICENSE.md for details.

const std = @import("std");
const args = @import("args");
const builtin = @import("builtin");
const common = @import("common");
const build_options = @import("options");
const analysis = @import("analysis.zig");
const gui = @import("gui.zig");

const path = std.Io.Dir.path;
const String = []const u8;
const c = @import("c_launcher");

const log = std.log.scoped(.Launcher);
const original_lib_dir: ?String = switch (builtin.os.tag) {
    .macos => null,
    .linux => "/usr/lib",
    .windows => "C:\\Windows\\System32",
    else => @compileError("Unsupported OS"),
};
const default_dll_names = .{ "opengl32.dll", "vulkan-1.dll" };
const DynLib = if (builtin.os.tag == .windows) common.WinDynLib else std.DynLib;
/// zlinter-disable-next-line no_unsafe_undefined - initialized in `findDeshader()`
var deshader_lib: DynLib = undefined;
/// zlinter-disable-next-line no_unsafe_undefined - initialized in main()
var this_dir: String = undefined;
var will_show_gui = false;
var yes_to_replace = false;
var specified_libs_dir: ?String = null;
var specified_deshader_path: ?String = null;

// zlinter-disable require_doc_comment
// zlinter-disable no_global_vars
pub fn main(init: std.process.Init) !u8 {
    try common.init();
    defer common.deinit();

    var cli_args = try args.parseForCurrentProcess(Args, init, .print);
    defer cli_args.deinit();

    // Exclude launcher process from deshader interception
    var this_path_from_args = false;
    const this_path = std.process.executablePathAlloc(common.io, common.allocator) catch blk: {
        this_path_from_args = true;
        break :blk cli_args.executable_name.?; //To workaround wine realpath() bug
    };
    defer if (!this_path_from_args) common.allocator.free(this_path);
    try common.env.appendList(common.env_prefix ++ "IGNORE_PROCESS", this_path);

    // Start editor process if this is the forked launcher process (dedicated for editor)
    if (common.env.get(gui.deshader_gui_url)) |url| {
        try gui.guiProcess(url, "Deshader Editor");
        return 0;
    }

    if (cli_args.options.commands) |cm| if (cm.len == 0) {
        cli_args.options.commands = common.env.get(common.env_prefix ++ "COMMANDS") orelse
            // Set to default value if some program wil be started. Otherwise only editor will be shown.
            if (cli_args.positionals.len > 0) common.default_ws_url else null;
    };
    if (cli_args.options.lsp) |l| if (l.len == 0) {
        cli_args.options.lsp = common.env.get(common.env_prefix ++ "LSP") orelse common.default_lsp_url;
    };
    if (cli_args.options.port) |p| if (p == 0) {
        cli_args.options.port = get_port: {
            if (common.env.get(common.env_prefix ++ "PORT")) |portString| {
                if (std.fmt.parseInt(u16, portString, 10)) |parsedPort| {
                    break :get_port parsedPort;
                } else |err| {
                    log.err("Invalid port: {any}. Using default {d}", .{ err, common.default_editor_port_n });
                }
            }
            break :get_port common.default_editor_port_n;
        };
    };

    const cwd = std.Io.Dir.cwd();
    this_dir = path.dirname(this_path) orelse ".";

    yes_to_replace = cli_args.options.replace;
    specified_deshader_path = cli_args.options.deshader orelse common.env.get(common.env_prefix ++ "LIB");

    // Show gui when no arguments are provided
    const gui_env = common.env.get(common.env_prefix ++ "GUI");
    const explicit_gui = cli_args.options.editor;
    cli_args.options.editor = common.env.isYes(gui_env) or cli_args.options.editor or
        (cli_args.positionals.len == 0 and cli_args.raw_start_index == null);
    will_show_gui = cli_args.options.gui or cli_args.options.editor;

    if (cli_args.options.gui) {
        return runWithGUI();
    } else {
        if (cli_args.options.help or (!will_show_gui and cli_args.positionals.len == 0)) {
            var stderr_buf: [4096]u8 = undefined;
            var stderr_writer = std.Io.File.stderr().writer(common.io, &stderr_buf);
            try stderr_writer.interface.print(
                \\Usage: deshader-run [options] <program> [args...]
                \\Options:
                \\  -b, --background        Start Editor server in background (daemon mode)
                \\  -c, --commands <uri>    Set the URI for the commands protocol (default {s}) (fallback to env DESHADER_WS)
                \\  -D, --directory <dir>   Set the working directory for the target program
                \\  -d, --deshader <path>   Set the path to the Deshader library (fallback to env DESHADER_LIB)
                \\  -e, --editor            Show Editor GUI (default when run without arguments)
                \\  -g, --gui               Show configuration GUI
                \\  -h, --help              Show this help
                \\  -H, --hidden            Start Editor hidden, accept commands from stdin
                \\  -L, --libs <dir>        Set the directory for the libraries (fallback to env DESHADER_LIB_ROOT)
                \\  -l, --lsp <uri>         GLSL Language Server URI (protocol, IP and port) (default {s}) (fallback to env DESHADER_LSP)
                \\  -p, --port <port>       Port for Editor GUI server (default 8080) (fallback to env DESHADER_PORT)
                \\  -v, --version           Print the version of the Deshader library and exit
                \\  -w, --whitelist <y/n>   Whitelist the target process for Deshader operation (default)
                \\  -y, --replace           Answer yes to all library replacement questions
                \\
            , .{ common.default_ws_url, common.default_lsp_url });
            try stderr_writer.interface.flush();
            return 0;
        }

        specified_libs_dir = cli_args.options.libs orelse common.env.get(common.env_prefix ++ "LIB_ROOT");
        if (specified_libs_dir) |s| { //convert to realpath
            specified_libs_dir = try cwd.realPathFileAlloc(common.io, s, common.allocator);
        }

        if (cli_args.options.version) {
            const d = try findDeshader();
            defer common.allocator.free(d);
            defer deshader_lib.close();
            const deshader_version = deshader_lib.lookup(*const fn (?*[*:0]const u8) callconv(.c) void, "deshaderVersion") orelse {
                log.err("Could not find deshaderVersion symbol in the Deshader Library.", .{});
                return 2;
            };
            // zlinter-disable-next-line no_unsafe_undefined deshader_version assigns version through the pointer before use.
            var version: [*:0]const u8 = undefined;
            deshader_version(&version);
            var stdout_buf: [256]u8 = undefined;
            var stdout_writer = std.Io.File.stdout().writer(common.io, &stdout_buf);
            try stdout_writer.interface.print("{s}\n", .{version});
            try stdout_writer.interface.flush();
            return 0;
        }

        //
        // Start background services
        //

        // Editor GUI
        var editor_presentation: enum {
            hidden,
            server,
            shown,
        } = .shown;
        if (cli_args.options.background) {
            editor_presentation = .server;
        } else if (cli_args.options.hidden) {
            editor_presentation = .hidden;
        } else if (gui_env) |g| {
            if (std.ascii.eqlIgnoreCase(g, "bg")) {
                editor_presentation = .server;
            } else if (std.ascii.eqlIgnoreCase(g, "hidden")) {
                editor_presentation = .hidden;
            }
        }
        if (editor_presentation != .shown) {
            try gui.serverStart(cli_args.options.port.?, .{
                .commands_url = cli_args.options.commands,
                .lsp_host = cli_args.options.lsp,
            });
        }
        if ((cli_args.options.editor and editor_presentation == .shown) or explicit_gui) {
            try gui.editorShow(cli_args.options.port.?, .{
                .commands_host = cli_args.options.commands,
                .lsp_host = cli_args.options.lsp,
            });
        }

        // Language Server
        if (cli_args.options.lsp) |lsp| if (lsp.len > 0) {
            const uri = std.Uri.parse(lsp) catch |e| fallback: {
                log.err("Could not parse LSP URL: {s} ({}), using default {s}", .{ lsp, e, common.default_lsp_url });
                break :fallback std.Uri{ .port = common.default_lsp_port_n, .scheme = "ws" };
            };
            const h = if (uri.host) |ho| try common.allocator.print("{}", .{std.fmt.alt(ho, .formatRaw)}) else null;
            defer if (h) |ho| common.allocator.free(ho);
            const p = uri.port orelse common.default_lsp_port_n;
            if (try common.isPortFree(h, p)) {
                try analysis.serverStart(p); // TODO obey host specification
            } else {
                log.err("Could not start LSP on port {s}", .{lsp});
            }
        };

        // Shared between the target watcher and the stdin controller thread.
        // Declared here (in the enclosing scope, not the `positionals` block
        // below) because the controller thread outlives that block while the
        // editor session runs.
        var running = true;
        var terminate: std.Io.Condition = .init;
        var terminate_mutex: std.Io.Mutex = .init;

        if (cli_args.positionals.len > 0) {
            // Find Deshader
            const deshader_lib_path = try findDeshader();
            defer common.allocator.free(deshader_lib_path);
            defer deshader_lib.close();

            if (builtin.os.tag == .windows) {
                try common.env.appendListWith("PATH", path.dirname(deshader_lib_path) orelse ".", ";");
            }

            if (cli_args.options.whitelist) {
                // Whitelist only the target process
                const process_name = std.Io.Dir.path.basename(cli_args.positionals[0]);
                try common.env.appendList(common.env_prefix ++ "PROCESS", process_name);
                log.debug("Setting DESHADER_PROCESS to {?s}", .{common.env.get(common.env_prefix ++ "PROCESS")});
            }

            if (cli_args.options.commands) |uri| {
                common.env.set(common.env_prefix ++ "COMMANDS", uri);
            }

            //
            // Start the target process
            //

            var deshader_path_buffer = try common.allocator.alloc(if (builtin.os.tag == .windows) u16 else u8, std.Io.Dir.max_name_bytes);
            defer common.allocator.free(deshader_path_buffer);
            const deshader_path = switch (builtin.os.tag) {
                .windows => blk: {
                    const len = c.GetModuleFileNameW(
                        @ptrFromInt(@intFromPtr(deshader_lib.dll)),
                        @ptrCast(deshader_path_buffer),
                        std.Io.Dir.max_path_bytes - 1,
                    );
                    if (len == 0) return error.DeshaderPathResolutionFailed;
                    break :blk try std.unicode.utf16LeToUtf8Alloc(common.allocator, deshader_path_buffer[0..len]);
                },
                .linux => resolve: {
                    if (c.dlinfo(deshader_lib.inner.handle, c.RTLD_DI_ORIGIN, @ptrCast(deshader_path_buffer)) != 0) {
                        log.err("Failed to get deshader library path. Error: {?s}", .{common.c_api.dlerror()});
                        return error.DeshaderPathResolutionFailed;
                    }
                    break :resolve try path.join(
                        common.allocator,
                        &[_]String{ deshader_path_buffer[0..std.mem.findScalar(u8, deshader_path_buffer, 0).?], build_options.deshaderLibName },
                    );
                },
                .macos => resolve: {
                    const version_symbol = deshader_lib.lookup(*const anyopaque, "deshaderVersion") orelse {
                        log.err("Could not find deshaderVersion symbol in the Deshader Library.", .{});
                        return error.DeshaderVersionNotFound;
                    };
                    var info: c.Dl_info = undefined;
                    if (c.dladdr(version_symbol, &info) == 0) {
                        return error.DlAddr;
                    } else {
                        break :resolve try common.allocator.dupe(u8, std.mem.span(info.dli_fname));
                    }
                },
                else => @compileError("Unsupported OS"),
            };
            defer common.allocator.free(deshader_path);

            log.info("Using deshader at {s}", .{deshader_path});

            //
            // Start target
            //

            // Run the specified program with deshader
            var realpath_not_working = false;
            const target_realpath = cwd.realPathFileAlloc(common.io, cli_args.positionals[0], common.allocator) catch |err| blk: {
                switch (err) {
                    error.OutOfMemory => return err,
                    error.Unexpected => {
                        realpath_not_working = true;
                        break :blk cli_args.positionals[0]; //To workaround wine bug
                    },
                    else => {
                        log.err("Program {s} not accessible: {any}", .{ cli_args.positionals[0], err });
                    },
                }
                return err;
            };
            defer if (!realpath_not_working) common.allocator.free(target_realpath);
            var target = try std.process.spawn(common.io, .{
                .argv = cli_args.positionals,
                .cwd = if (cli_args.options.directory) |w| .{ .path = w } else .inherit,
                .expand_arg0 = .no_expand,
            });

            if (specified_libs_dir orelse original_lib_dir) |dir| {
                common.env.set(common.env_prefix ++ "LIB_ROOT", dir);
                log.debug("Setting DESHADER_LIB_ROOT to {s}", .{dir});
            }
            if (builtin.os.tag == .windows) {
                const symlink_dir = path.dirname(target_realpath) orelse ".";
                // Symlink deshader to this directory
                const deshader_dir = path.dirname(deshader_path) orelse ".";
                {
                    const full_dir = try common.getFullPath(common.allocator, deshader_dir);
                    defer common.allocator.free(full_dir);
                    const full_symlinkdir = try common.getFullPath(common.allocator, symlink_dir);
                    defer common.allocator.free(full_symlinkdir);
                    if (!std.ascii.eqlIgnoreCase(full_dir, full_symlinkdir)) {
                        try symlinkLibToLib(cwd, yes_to_replace, .{
                            .target_path = deshader_path,
                            .symlink_dir = symlink_dir,
                            .dll_name = build_options.deshaderLibName,
                        });

                        inline for (build_options.dependencies) |lib| {
                            const target_path = try path.join(common.allocator, &.{ deshader_dir, lib });
                            defer common.allocator.free(target_path);
                            try symlinkLibToLib(cwd, yes_to_replace, .{
                                .target_path = target_path,
                                .symlink_dir = symlink_dir,
                                .dll_name = lib,
                            });
                        }
                    }
                }
                const local_deshader = try path.join(common.allocator, &[_]String{ symlink_dir, build_options.deshaderLibName });
                defer common.allocator.free(local_deshader);

                // DLL replacement: symlink opengl32.dll and vulkan-1.dll to the symlinked Deshader
                inline for (default_dll_names) |lib| {
                    try symlinkLibToLib(cwd, yes_to_replace, .{
                        .target_path = local_deshader,
                        .symlink_dir = symlink_dir,
                        .dll_name = lib,
                    });
                }
                const extra_lib_paths = common.env.get(common.env_prefix ++ "HOOK_LIBS");
                if (extra_lib_paths) |eln| {
                    var extra_lib_it = std.mem.splitScalar(u8, eln, ':');
                    while (extra_lib_it.next()) |lib| {
                        try symlinkLibToLib(cwd, yes_to_replace, .{
                            .target_path = local_deshader,
                            .symlink_dir = symlink_dir,
                            .dll_name = lib,
                        });
                    }
                }
            } else {
                try common.env.appendList(common.env.library_preload, deshader_path);
            }
            if (builtin.target.os.tag != .windows) {
                _ = c.setpgid(target.id.?, 0); // Put the target in its own process group so all subprocesses will exit with it
            }
            log.info("Launched PID {d}", .{if (builtin.target.os.tag == .windows) c.GetProcessId(target.id.?) else target.id.?});

            // zwanzig-disable: stack-escape-engine
            var target_watcher = try std.Thread.spawn(.{}, struct {
                fn spawn(ch: *std.process.Child, co: *std.Io.Condition, m: *std.Io.Mutex, r: *bool) !void {
                    _ = common.process.wailNoFailReport(common.io, ch);
                    r.* = false;
                    m.lockUncancelable(common.io);
                    defer m.unlock(common.io);
                    co.broadcast(common.io);
                }
            }.spawn, .{ &target, &terminate, &terminate_mutex, &running });

            // On error paths the watcher may still be waiting for the target
            // (joining could hang), so detach instead.
            errdefer target_watcher.detach();

            // Controller thread - allows the user to request termination or show the editor again
            // zwanzig: process-lifetime by design - the controller stays
            // blocked on stdin while main runs, only reads main's stack/args
            // while main is alive, and the process exits (killing it) right
            // after main returns.
            var controller_thread = try std.Thread.spawn(.{}, controller, .{ &terminate, &terminate_mutex, &running, cli_args });
            controller_thread.detach();

            // Wait for the target to finish or for the user to request termination
            terminate_mutex.lockUncancelable(common.io);
            terminate.wait(common.io, &terminate_mutex) catch |err| switch (err) {
                error.Canceled => unreachable,
            };
            // Release the mutex before killing/joining so the watcher can
            // finish: it locks the mutex right after the target exits.
            terminate_mutex.unlock(common.io);

            if (running) { // If the target is still running (termination was requested), kill it
                if (builtin.target.os.tag == .windows) {
                    target.kill(common.io);
                } else {
                    try std.posix.kill(-target.id.?, std.posix.SIG.TERM); // Kill the entire process group
                    std.Io.Clock.Duration.sleep(.{
                        .raw = .fromMilliseconds(200),
                        .clock = .awake,
                    }, common.io) catch |err| {
                        log.err("Failed to sleep while waiting for target: {}", .{err});
                    }; // Wait for the target to exit
                    std.posix.kill(-target.id.?, std.posix.SIG.KILL) catch |err| {
                        log.err("Failed to kill target process group: {}", .{err});
                    };
                }
            }

            // The watcher has finished with `target`, `running`, `terminate`
            // and `terminate_mutex` by now; join so it cannot outlive them.
            target_watcher.join();
            // zwanzig-enable: stack-escape-engine
        }
        if (cli_args.options.editor) {
            switch (editor_presentation) {
                .server => {
                    log.info("Joining with editor server thread", .{});
                    if (builtin.os.tag != .windows) {
                        _ = c.signal(c.SIGCHLD, c.SIG_IGN);
                        _ = c.signal(c.SIGHUP, c.SIG_IGN);
                        _ = c.umask(0);
                        _ = c.setsid();
                        var fd = c.sysconf(c._SC_OPEN_MAX);
                        while (fd > 0) : (fd -= 1) {
                            _ = c.close(@intCast(fd));
                        }
                        _ = c.freopen("/dev/null", "r", c.stdin);
                        _ = c.freopen("/dev/null", "w", c.stdout);
                        _ = c.freopen("/dev/null", "w", c.stderr);
                    }
                    try gui.serverJoin();
                },
                .hidden => {
                    log.info(
                        "Editor is hidden. Runs on {d}. Use 'q' to quit, 'e' to show editor, 'h' for help",
                        .{cli_args.options.port orelse common.default_editor_port_n},
                    );
                    controller(null, null, null, cli_args) catch |e| if (e == error.NotOpenForReading) {
                        log.warn("Stdin closed. Contiuining without user input", .{});
                        try gui.serverJoin();
                    } else return e;
                },
                else => {},
            }
            gui.editorWait() catch |err| {
                log.err("Failed to wait for editor: {}", .{err});
            };
        }
        gui.serverStop() catch |err| {
            log.err("Failed to stop server: {}", .{err});
        };
    }
    return 0;
}

fn symlinkLibToLib(cwd: std.Io.Dir, yes: bool, options: struct { target_path: String, symlink_dir: String, dll_name: String }) !void {
    const target_path = options.target_path;
    const symlink_dir = options.symlink_dir;
    const dll_name = options.dll_name;
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const symlink_path = try path.join(common.allocator, &[_]String{ symlink_dir, dll_name });
    defer common.allocator.free(symlink_path);

    var stdout_buf: [1024]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(common.io, &stdout_buf);
    const stdout = &stdout_writer.interface;
    var stdin_buf: [1024]u8 = undefined;
    var stdin_reader = std.Io.File.stdin().reader(common.io, &stdin_buf);
    const stdin = &stdin_reader.interface;
    if (cwd.access(common.io, symlink_path, .{})) {
        log.debug("Symlink at {s} already exists", .{symlink_path});
        if (cwd.readLink(common.io, symlink_path, &buffer)) |previous_len| {
            const previous_target = buffer[0..previous_len];
            if (std.mem.eql(u8, previous_target, target_path)) {
                try stdout.print("Symlink at {s} to {s} already exists\n", .{ symlink_path, previous_target });
                try stdout.flush();
            } else {
                while (!yes and blk: {
                    try stdout.print("Do you want to replace symlink at {s} to {s} by Deshader [y/N]?\n", .{ symlink_path, previous_target });
                    try stdout.flush();
                    const input = try stdin.takeDelimiter('\n') orelse break :blk true; //repeat
                    if (input.len > 0 and std.ascii.toLower(input[0]) == 'y') break :blk false;
                    if (input.len > 0 and std.ascii.toLower(input[0]) == 'n') return;
                    break :blk true; //repeat
                }) {}
            }
        } else |err| {
            log.debug("Failed to read link {s}: {}. Treating as non-symlink/file", .{ symlink_path, err });

            while (!yes and blk: {
                try stdout.print("Do you want to replace file {s} by a symlink to {s} [y/N]?\n", .{ symlink_path, target_path });
                try stdout.flush();
                const input = try stdin.takeDelimiter('\n') orelse break :blk true; //repeat
                if (input.len > 0 and std.ascii.toLower(input[0]) == 'y') break :blk false;
                if (input.len > 0 and std.ascii.toLower(input[0]) == 'n') return;
                break :blk true; //repeat
            }) {}
        }
        try cwd.deleteFile(common.io, symlink_path);
    } else |err| {
        err catch {};
    }

    try common.symlinkOrCopy(cwd, target_path, symlink_path);
    log.info("Created symlink at {s} to {s}", .{ symlink_path, target_path });
}

fn dlopenAbsolute(p: String) !DynLib {
    // WinDynLib.open (Windows) and std.DynLib.open (POSIX) have the same behavior here.
    return DynLib.open(p);
}
fn browseFile() ?String {
    // zlinter-disable-next-line no_unsafe_undefined - assigned right after by NFD
    var out_path: [*:0]c.nfdchar_t = undefined;
    // NFD-Extended's NFD_OpenDialog macro maps to NFD_OpenDialogU8(outPath, filterList, filterCount, defaultPath)
    const result: c.nfdresult_t = c.NFD_OpenDialog(@ptrCast(&out_path), null, 0, null);
    switch (result) {
        c.NFD_OKAY => return std.mem.span(out_path),
        c.NFD_CANCEL => return null,
        else => {
            log.err("NFD error: {s}", .{std.mem.span(c.NFD_GetError())});
            return null;
        },
    }
}

fn runWithGUI() !u8 {
    if (builtin.os.tag == .windows) {
        _ = c.FreeConsole();
    }
    // Run the GUI
    try launcherGUI();
    return 0;
}

const SearchPaths = struct {
    i: usize = 0,

    pub fn nextAlloc(self: *@This()) !?String {
        self.i += 1;
        switch (self.i - 1) {
            0 => return try common.allocator.dupe(u8, specified_deshader_path orelse return self.nextAlloc()), // DESHADER_LIB as absolute path
            1 => return try std.Io.Dir.path.join(
                common.allocator,
                &.{ specified_deshader_path orelse return self.nextAlloc(), build_options.deshaderLibName },
            ), // DESHADER_LIB as directory
            2 => { // libdeshader.so in cwd
                if (std.Io.Dir.cwd().access(common.io, build_options.deshaderLibName, .{})) {
                    return try common.getFullPath(common.allocator, build_options.deshaderLibName);
                } else |_| {
                    return self.nextAlloc();
                }
            },
            // RPATH-like relative path
            3 => return try std.Io.Dir.path.join(common.allocator, &.{ this_dir, build_options.deshaderRelativeRoot, build_options.deshaderLibName }),
            4 => return try common.allocator.dupe(u8, build_options.deshaderLibName), // Just the library name
            5 => { // Pick from system directories
                if (will_show_gui) {
                    const err =
                        \\Failed to load Deshader library. Specify its location in environment variable DESHADER_LIB. Would you like to find it now?"
                    ;
                    switch (builtin.os.tag) {
                        .windows => {
                            const result = c.MessageBoxA(null, err, "Deshader Error", c.MB_OK | c.MB_ICONERROR);
                            if (result == c.IDOK) {
                                return browseFile() orelse self.nextAlloc();
                            }
                        },
                        .linux => {
                            // TODO show open file dialog
                            _ = c.gtk_init_check(null, null);
                            _ = c.gtk_message_dialog_new(null, c.GTK_DIALOG_MODAL, c.GTK_MESSAGE_ERROR, c.GTK_BUTTONS_OK, err);
                        },
                        else => {},
                    }
                }
                // orelse next
                return self.nextAlloc();
            },
            else => return null,
        }
    }
};

pub fn launcherGUI() !void {
    const content = @embedFile("launcher.html");
    const result_len = std.base64.standard.Encoder.calcSize(content.len);
    const preamble = "data:text/html;base64,";
    const result = try common.allocator.alloc(u8, result_len + preamble.len);
    defer common.allocator.free(result);

    @memcpy(result[0..preamble.len], preamble);
    _ = std.base64.standard.Encoder.encode(result[preamble.len..], content);

    try gui.guiProcess(result, "Deshader Launcher");
}

const Args = struct {
    background: bool = false,
    commands: ?String = "",
    directory: ?String = null,
    deshader: ?String = null,
    editor: bool = false,
    gui: bool = false,
    help: bool = false,
    hidden: bool = false,
    libs: ?String = null,
    lsp: ?String = "",
    port: ?u16 = 0,
    replace: bool = false,
    version: bool = false,
    whitelist: bool = true,

    pub const shorthands = .{
        .b = "background",
        .c = "commands",
        .D = "directory",
        .d = "deshader",
        .e = "editor",
        .g = "gui",
        .h = "help",
        .H = "hidden",
        .L = "libs",
        .l = "lsp",
        .p = "port",
        .y = "replace",
        .v = "version",
        .w = "whitelist",
    };
};

fn controller(
    condition: ?*std.Io.Condition,
    mutex: ?*std.Io.Mutex,
    run: ?*bool,
    cli: args.ParseArgsResult(Args, null),
) !void {
    var stdin_buffer: [1024]u8 = undefined;
    var stdin_file = std.Io.File.stdin();
    var stdin_reader = stdin_file.reader(common.io, &stdin_buffer);
    while (run == null or run.?.*) {
        const n = try stdin_reader.interface.takeDelimiterExclusive('\n');
        if (std.ascii.eqlIgnoreCase(n, "q")) {
            if (mutex) |m| {
                m.lockUncancelable(common.io);
                defer m.unlock(common.io);
                if (condition) |con| con.broadcast(common.io);
            }
            gui.serverStop() catch |err| {
                log.err("Failed to stop server: {}", .{err});
            };
            gui.editorTerminate() catch |err| {
                log.err("Failed to terminate editor: {}", .{err});
            };
            return;
        } else if (std.ascii.eqlIgnoreCase(n, "e")) {
            gui.editorShow(cli.options.port.?, .{
                .commands_host = cli.options.commands,
                .lsp_host = cli.options.lsp,
            }) catch |err| {
                log.err("Failed to show editor: {}", .{err});
            };
        } else {
            var stderr_buffer: [1024]u8 = undefined;
            var stderr_writer = std.Io.File.stderr().writer(common.io, &stderr_buffer);
            try stderr_writer.interface.writeAll(
                \\Commands:
                \\  q - Quit
                \\  e - Show Editor
                \\  h - Show this help
                \\
            );
            try stderr_writer.interface.flush();
        }
    }
}

fn findDeshader() !String {
    var search = SearchPaths{};
    return while (try search.nextAlloc()) |lib_path| {
        log.debug("Trying {s}", .{lib_path});
        deshader_lib = dlopenAbsolute(lib_path) catch {
            log.info("Deshader not found at {s}: {?s}", .{ lib_path, common.c_api.dlerror() });
            common.allocator.free(lib_path);
            continue;
        };
        break lib_path;
    } else {
        log.err("Failed to find deshader library", .{});
        return error.DeshaderNotFound;
    };
}
