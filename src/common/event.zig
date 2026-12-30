const std = @import("std");
const builtin = @import("builtin");
const log = @import("log.zig").deshader_log;

/// Event bus / Event queue.
///
/// When `Async` is true, events are queued will wait to be processed by `processQueue`.
/// Otherwise, events are processed immediately by all listeners.
// zlinter-disable-next-line function_naming - Async can be TitleCase to not mess with Zig's async
pub fn EventDispatcher(Event: type, comptime Async: bool) type {
    return struct {
        allocator: std.mem.Allocator,
        listeners: std.ArrayList(struct { listener: *const GenericListener, context: ?*anyopaque }) = .empty,
        queue: if (Async) std.ArrayList(struct {
            event: Event,
            arena: std.heap.ArenaAllocator,
            from: if (builtin.optimize == .debug) ?*std.lang.StackTrace else void,
        }) else void = if (Async) .empty,

        const Self = @This();
        pub const GenericListener = Listener(?*anyopaque);
        /// Event listener function signature type definition.
        /// - `Context`: Type of the listener's user-provided context pointer.
        pub fn Listener(Context: type) type {
            return fn (context: Context, event: Event, allocator: std.mem.Allocator) anyerror!void;
        }

        /// `context` must be a pointer. Pass `null` for no context. The listener then must have the first argument as `_: ?*const anyopaque`.
        /// - `context`: User-provided pointer or `null` to pass into the listener.
        /// - `listener`: Function pointer implementing the event listener callback.
        /// Errors:
        /// - `std.mem.Allocator.Error`: Returned when appending the listener to the internal list fails.
        pub fn addListener(self: *@This(), context: anytype, listener: *const Listener(PointerOrNull(@TypeOf(context)))) !void {
            try self.listeners.append(
                self.allocator,
                .{ .listener = @ptrCast(listener), .context = if (@TypeOf(context) == @TypeOf(null)) null else @ptrCast(context) },
            );
        }

        /// Usable only for sync buses.
        /// - `event`: Event instance to dispatch immediately.
        /// Errors:
        /// - `std.mem.Allocator.Error`: Returned when initializing the arena allocator.
        /// - `anyerror`: Returned if any listener fails while handling the event.
        pub fn dispatch(self: *Self, event: Event) !void {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            for (self.listeners.items) |listener| {
                try listener.listener(listener.context, event, arena.allocator());
            }
        }

        /// Usable only by sync buses
        /// - `event`: Event instance to dispatch immediately.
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
        /// - `event`: Event instance to queue.
        /// - `arena`: Arena allocator associated with the event lifecycle.
        /// Errors:
        /// - `std.mem.Allocator.Error`: Returned when appending the event to the asynchronous queue fails.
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
        /// Errors:
        /// - `std.mem.Allocator.Error`: Returned if memory operations fail during queue processing.
        /// - `anyerror`: Returned if any listener encounters an error handling a queued event.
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

        /// Initializes an EventDispatcher instance.
        /// - `allocator`: Memory allocator used for internal lists and queues.
        pub fn init(allocator: std.mem.Allocator) @This() {
            return @This(){
                .allocator = allocator,
            };
        }

        /// Deinitializes the EventDispatcher instance, releasing all listeners and queued events.
        pub fn deinit(self: *@This()) void {
            self.listeners.deinit(self.allocator);
            if (Async) self.queue.deinit(self.allocator);
        }
    };
}
// zlinter-enable require_doc_comment

fn PointerOrNull(T: type) type {
    return if (T == @TypeOf(null)) ?*const anyopaque else T;
}
