const std = @import("std");
const builtin = @import("builtin");
const debug_mode = builtin.optimize == .debug;
// Waiter:
//
//                v---<-----<------O
// |-> idle -> drawing -> paused ->|
// O-----<----<---v
//

/// An agent that waits for a value to be requested, orders it from the producer (which waits when there are no requests),
///  and returns it to the requester.
///
/// `Response` should be a union of all possible message outputs.
pub fn Waiter(Request: type, Response: type) type {
    return struct {
        eaten: std.Io.Condition = .init,
        eaten_mutex: std.Io.Mutex = .init,
        /// zlinter-disable-next-line no_unsafe_undefined - the default value should not be read
        payload: Payload = .{ .response = undefined },

        /// To be used by the producer when it wants to wait for a request
        requested: std.Io.Condition = .init,
        requested_mutex: std.Io.Mutex = .init,

        responded: std.Io.Condition = .init,
        responded_mutex: std.Io.Mutex = .init,

        responding: if (debug_mode) bool else void = if (debug_mode) false else {
            // no response tracking in release builds
        },

        const Self = @This();

        const Payload = union(enum) {
            request: Request,
            response: Response,
        };

        /// To be called by the requester.
        /// After the requester ended working with the requested resource, it should call `eatingDone()`
        pub fn request(self: *Self, io: std.Io, req: Request) Response {
            {
                self.requested_mutex.lockUncancelable(io);
                defer self.requested_mutex.unlock(io);
                self.payload = .{ .request = req };
            }
            self.requested.signal(io);

            self.responded_mutex.lockUncancelable(io);
            defer self.responded_mutex.unlock(io);
            self.responded.wait(io, &self.responded_mutex) catch |err| switch (err) {
                error.Canceled => unreachable,
            };
            // Now the payload is filled with the response
            return self.payload.response;
        }

        /// To be called by the requester.
        pub fn eatingDone(self: *Self, io: std.Io) void {
            self.eaten_mutex.lockUncancelable(io);
            defer self.eaten_mutex.unlock(io);
            self.eaten.signal(io);
        }

        /// To be called by the producer
        pub fn respond(self: *Self, io: std.Io, response: Response) void {
            {
                self.responded_mutex.lockUncancelable(io);
                if (debug_mode) {
                    if (self.responding) {
                        std.debug.panic("Multiple respond handler called at the same time", .{});
                    }
                }
                defer if (debug_mode) {
                    self.responding = false;
                };
                defer self.responded_mutex.unlock(io);

                self.payload = .{ .response = response };
            }
            self.responded.signal(io);
        }

        /// Responds and waits until the response is consumed/eaten.
        pub fn respondWaitEaten(self: *Self, io: std.Io, response: Response) void {
            self.respond(io, response);

            self.eaten_mutex.lockUncancelable(io);
            defer self.eaten_mutex.unlock(io);
            self.eaten.wait(io, &self.eaten_mutex) catch |err| switch (err) {
                error.Canceled => unreachable,
            };
        }

        /// To be called by the producer.
        /// Checks if there is any request awaiting a response.
        pub fn requests(self: *Self, io: std.Io) ?Request {
            if (self.responded_mutex.tryLock()) {
                self.responded_mutex.unlock(io);
                return switch (self.payload) {
                    .request => |req| req,
                    else => null,
                };
            } else if (debug_mode and self.responding) {
                std.debug.panic("Bad synchronization in calling `requests` and `respond` functions.", .{});
            } else {
                self.requested_mutex.lockUncancelable(io);
                return self.payload.request;
            }
        }
    };
}
