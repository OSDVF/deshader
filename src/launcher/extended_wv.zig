// Copyright (C) 2025  Ondřej Sabela
//
// SPDX-License-Identifier: LicenseRef-MITNC-1.1
// Rights-Reserved: TDM reserved under EU 2019/790 Art. 4(3), subject to LICENSE
//
// This file is part of Deshader and is licensed under the
// MIT + No Capture License (MITNC-1.1). See LICENSE.md for details.

const std = @import("std");
const builtin = @import("builtin");
const common = @import("common");
const positron = @import("positron");
const log = std.log.scoped(.wGUI);

const String = []const u8;
const ZString = [:0]const u8;
const c_launcher = @import("c_launcher");

pub const State = struct {
    view: *positron.View,
    terminate: std.Io.Condition = .init,
    terminate_mutex: std.Io.Mutex = .init,
    run_seq: ZString = "",
    /// Is the subprocess target running
    running: bool = false,
    /// zlinter-disable-next-line no_unsafe_undefined - will be assigned in `run()`
    target: std.process.Child = undefined,

    /// Returns the web view instance.
    pub fn getWebView(self: *@This()) *positron.View {
        return self.view;
    }

    /// Terminates the running target process.
    pub fn terminateTarget(self: *@This()) void {
        self.terminate_mutex.lockUncancelable(common.io);
        defer self.terminate_mutex.unlock(common.io);
        self.terminate.broadcast(common.io);

        if (self.running) { // If the target is still running (termination was requested), kill it
            if (builtin.target.os.tag == .windows) {
                self.target.kill(common.io);
            } else {
                const id = self.target.id orelse return;
                std.posix.kill(-id, std.posix.SIG.TERM) catch |err| {
                    log.err("Failed to terminate target: {}", .{err});
                    return;
                }; // Kill the entire process group
                std.Io.Clock.Duration.sleep(.{ .raw = .fromMilliseconds(200), .clock = .awake }, common.io) catch |err| {
                    log.err("Failed to sleep while waiting for target: {}", .{err});
                }; // zlinter-disable-next-line no_swallow_error
                std.posix.kill(-id, std.posix.SIG.KILL) catch |err| {
                    log.err("Failed to kill target process group: {}", .{err});
                };
            }
        }
    }

    /// Handles raw execution requests from the web view.
    pub fn runRaw(self: *@This(), seq: ZString, req: ZString) void {
        self.run_seq = seq;
        const Args = struct { argv: []String, directory: String, env: std.json.ArrayHashMap(String) };

        const args = std.json.parseFromSlice([]const Args, common.allocator, req, .{ .ignore_unknown_fields = true }) catch |err| {
            log.err("Failed to parse JSON: {}", .{err});
            self.view.@"return"(seq, .{
                .failure = "\"Failed to parse JSON\"",
            });
            return;
        };
        defer args.deinit();

        // To wrap error handling
        run(self, args.value[0].argv, args.value[0].directory, args.value[0].env) catch |err| {
            log.err("Failed to run target: {}", .{err});
            self.view.@"return"(seq, .{
                .failure = "\"Failed to run target\"",
            });
        };
    }

    /// The returned subprocess wil be in State.target
    pub fn run(s: *State, argv: []String, directory: String, env: ?std.json.ArrayHashMap(String)) !void {
        var list = std.ArrayList(String).empty;
        defer list.deinit(common.allocator);

        // Append launcher exe as the first argument
        const launcher = try common.selfExePath();

        try list.append(common.allocator, launcher);

        for (argv) |arg| {
            try list.append(common.allocator, arg);
        }

        if (env) |e| {
            var env_it = e.map.iterator();
            while (env_it.next()) |entry| {
                common.env.set(entry.key_ptr.*, entry.value_ptr.*);
            }
        }
        const env_map = common.env.getMap();

        s.target = try std.process.spawn(common.io, .{
            .argv = list.items,
            .environ_map = env_map,
            .stdin = .inherit,
            .stdout = .inherit,
            .stderr = .inherit,
            .cwd = if (directory.len > 0) .{ .path = directory } else .inherit,
            .expand_arg0 = .no_expand,
        });
        s.running = true;

        if (builtin.target.os.tag != .windows) {
            _ = c_launcher.setpgid(s.target.id.?, 0); // Put the target in its own process group
        }
        log.info("Launched PID {d}, path {s}", .{
            if (builtin.target.os.tag == .windows) c_launcher.GetProcessId(s.target.id.?) else s.target.id.?,
            list.items[1],
        });
        // TODO redirect stdout to a websocket

        var run_thread = try std.Thread.spawn(.{}, struct {
            fn r(st: *State) !void {
                _ = common.process.wailNoFailReport(common.io, &st.target);

                if (st.run_seq.len > 0) {
                    st.view.@"return"(st.run_seq, .{
                        .success = "",
                    });
                    st.run_seq = "";
                }
                st.running = false;
                st.terminate_mutex.lockUncancelable(common.io);
                defer st.terminate_mutex.unlock(common.io);
                st.terminate.broadcast(common.io);
            }
        }.r, .{s});
        defer run_thread.detach();
    }

    /// Binds application functions to the web view.
    pub fn injectFunctions(self: *@This()) void {
        self.view.bind("browseFile", browseFile, self);
        self.view.bind("browseDirectory", browseDirectory, self);
        self.view.bindRaw("run", self, runRaw);
        self.view.bind("terminate", terminateTarget, self);
    }
};

/// Opens a file dialog and returns the selected path.
pub fn browseFile(_: *State, current: ZString) ?String {
    // zlinter-disable-next-line no_unsafe_undefined assigned right after by NFD
    var out_path: ?[*:0]c_launcher.nfdchar_t = undefined;
    const result: c_launcher.nfdresult_t = c_launcher.NFD_OpenDialog(@ptrCast(&out_path), null, 0, current.ptr);
    switch (result) {
        c_launcher.NFD_OKAY => return if (out_path) |o| std.mem.span(o) else null,
        c_launcher.NFD_CANCEL => return null,
        else => {
            log.err("NFD error: {s}", .{std.mem.span(c_launcher.NFD_GetError())});
            return null;
        },
    }
}

/// Opens a directory dialog and returns the selected path.
pub fn browseDirectory(_: *State, current: ZString) ?String {
    var out_path: ?[*:0]c_launcher.nfdchar_t = null;
    const result: c_launcher.nfdresult_t = c_launcher.NFD_PickFolder(@ptrCast(&out_path), current.ptr);
    switch (result) {
        c_launcher.NFD_OKAY => return if (out_path) |o| std.mem.span(o) else null,
        c_launcher.NFD_CANCEL => return null,
        else => {
            log.err("NFD error: {s}", .{std.mem.span(c_launcher.NFD_GetError())});
            return null;
        },
    }
}
