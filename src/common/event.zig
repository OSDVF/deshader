const builtin = @import("builtin");
const std = @import("std");
const log = @import("log.zig").DeshaderLog;

/// Event bus / Event queue.
///
/// When `Async` is true, events are queued will wait to be processed by `processQueue`.
/// Otherwise, events are processed immediately by all listeners.
pub fn EventDispatcher(comptime Event: type, comptime Async: bool) type {
    return struct {
        allocator: std.mem.Allocator,
        listeners: std.ArrayListUnmanaged(struct { listener: *const GenericListener, context: ?*anyopaque }) = .empty,
        queue: if (Async) std.ArrayListUnmanaged(struct {
            event: Event,
            arena: std.heap.ArenaAllocator,
            from: if (builtin.optimize == .debug) ?*std.builtin.StackTrace else void,
        }) else void = if (Async) .empty,

        const Self = @This();
        pub const GenericListener = Listener(?*anyopaque);
        // zwanzig false positive: Context is used in the returned fn type.
        // zwanzig-disable-next-line: unused-parameter
        pub fn Listener(Context: type) type {
            return fn (context: Context, event: Event, allocator: std.mem.Allocator) anyerror!void;
        }

        /// `context` must be a pointer. Pass `null` for no context. The listener then must have the first argument as `_: ?*const anyopaque`.
        pub fn addListener(self: *@This(), context: anytype, listener: *const Listener(PointerOrNull(@TypeOf(context)))) !void {
            try self.listeners.append(
                self.allocator,
                .{ .listener = @ptrCast(listener), .context = if (@TypeOf(context) == @TypeOf(null)) null else @ptrCast(context) },
            );
        }

        /// Usable only for sync buses.
        pub fn dispatch(self: *Self, event: Event) !void {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            for (self.listeners.items) |listener| {
                try listener.listener(listener.context, event, arena.allocator());
            }
        }

        /// Usable only by sync buses
        pub fn dispatchNoThrow(self: *Self, event: Event) void {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            for (self.listeners.items) |listener| {
                log.debug("Dispatch sync {} with context {x}.", .{ event, @intFromPtr(listener.context) });
                listener.listener(listener.context, event, arena.allocator()) catch |err| {
                    log.err("Error dispatching event {any}: {}\n", .{ event, err });
                };
            }
        }

        /// Usable only by async buses.
        /// The arena will be freed after the queue is emptied.
        pub fn dispatchAsync(self: *Self, event: Event, arena: std.heap.ArenaAllocator) !void {
            try self.queue.append(
                self.allocator,
                .{
                    .event = event,
                    .arena = arena,
                    .from = if (builtin.optimize == .debug) @errorReturnTrace() else {
                        // error return traces only exist in debug builds
                    },
                },
            );
        }

        /// Usable only by async buses.
        pub fn processQueue(self: *Self) !void {
            while (self.queue.popOrNull()) |event| {
                defer event.arena.deinit();
                for (self.listeners.items) |listener| {
                    try listener.listener(listener.context, event.event, event.arena.allocator());
                }
            }
        }

        /// Inform all listeners about the queued events.
        /// Usable only by async buses.
        pub fn processQueueNoThrow(self: *Self) void {
            for (self.queue.items) |*queued| {
                defer queued.arena.deinit();
                for (self.listeners.items) |listener| {
                    log.debug("Processing event {} with context {x}", .{ queued.event, @intFromPtr(listener.context) });
                    listener.listener(listener.context, queued.event, queued.arena.allocator()) catch |err| {
                        log.err("Error dispatching async listener {}: {}\n", .{ queued.event, err });
                    };
                }
            }
            self.queue.clearAndFree(self.allocator);
        }

        /// Processes one event from the queue and returns it.
        /// If there are no events in the queue, returns null.
        ///
        /// Usable only by async buses.
        pub fn processOne(self: *@This()) ?Event {
            var queued = self.queue.pop();
            if (queued) |*q| {
                defer q.arena.deinit();
                for (self.listeners.items) |listener| {
                    log.debug("Processing event {} with context {x}", .{ q.event, @intFromPtr(listener.context) });
                    listener.listener(listener.context, q.event, q.arena.allocator()) catch |err| {
                        log.err("Error dispatching async listener {}: {}\n", .{ q.event, err });
                    };
                }
                return q.event;
            }
            return null;
        }

        pub fn init(allocator: std.mem.Allocator) @This() {
            return @This(){
                .allocator = allocator,
            };
        }

        pub fn deinit(self: *@This()) void {
            self.listeners.deinit(self.allocator);
            if (Async) self.queue.deinit(self.allocator);
        }
    };
}

fn PointerOrNull(comptime T: type) type {
    return if (T == @TypeOf(null)) ?*const anyopaque else T;
}
