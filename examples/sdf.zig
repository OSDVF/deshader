const std = @import("std");
const gl = @import("gl");
const glfw = @import("zig_glfw");
const engine = @import("engine.zig");

const vertex_source = @embedFile("vertex.vert");
const fragment_source = @embedFile("sdf.frag");

const vertex_data = [_]f32{
    -1, -1, //
    1, -1, //
    -1, 1, //
    1,  1,
};

// zlinter-disable: no_gloal_vars
var w: gl.int = 640;
var h: gl.int = 480;
// zlinter-enable: no_gloal_vars

// zlinter-disable-next-line require_doc_comment
pub fn onResize(window: glfw.Window, width: u32, height: u32) void {
    _ = window;
    w = @intCast(width);
    h = @intCast(height);
    gl.Viewport(0, 0, w * 2, h * 2);
}

// Procedure table that will hold OpenGL functions loaded at runtime.
var procs: gl.ProcTable = undefined;
// count of seconds from the start of the program
// zlinter-disable-next-line declaration_naming
var iTime: f32 = 0;

// zlinter-disable-next-line require_doc_comment
pub fn main(init: std.process.Init) !void {
    const clock = std.Io.Clock.real;
    const start_time = clock.now(init.io);
    const power_save = std.fmt.parseInt(usize, init.environ_map.get("POWER_SAVE") orelse "0", 0) catch 0;
    engine.log.info("Showing a SDF window with GLFW and OpenGL", .{});
    // Initialize GLFW
    glfw.setErrorCallback(engine.errorCallback);
    if (!glfw.init(.{})) {
        engine.log.err("failed to initialize GLFW: {?s}", .{glfw.getErrorString()});
        std.process.exit(1);
    }
    defer glfw.terminate();

    // Create our window
    const window = glfw.Window.create(
        @intCast(w),
        @intCast(h),
        "SDF",
        null,
        null,
        .{ .opengl_profile = .opengl_core_profile, .context_version_major = 4, .context_version_minor = 0, .context_debug = true },
    ) orelse {
        engine.log.err("failed to create GLFW window: {?s}", .{glfw.getErrorString()});
        std.process.exit(1);
    };
    defer window.destroy();

    glfw.makeContextCurrent(window);

    if (!procs.init(glfw.getProcAddress)) {
        engine.log.err("failed to load some OpenGL functions", .{});
    }
    gl.makeProcTableCurrent(&procs);
    defer gl.makeProcTableCurrent(null);

    gl.DebugMessageCallback(engine.glDebugMessageCallback, null);

    window.setFramebufferSizeCallback(onResize);
    const initial_size = window.getFramebufferSize();
    onResize(window, initial_size.width, initial_size.height);

    const program = gl.CreateProgram();
    defer gl.DeleteProgram(program);
    const vertex = engine.createShader(vertex_source, gl.VERTEX_SHADER);
    const fragment = engine.createShader(fragment_source, gl.FRAGMENT_SHADER);
    // zlinter-disable: no_comment_out_code
    //gl.ObjectLabel(gl.SHADER, vertex, -1, "myvertex.vert");
    //gl.ObjectLabel(gl.SHADER, fragment, -1, "myfragment.frag");
    // zlinter-enable: no_comment_out_code
    gl.AttachShader(program, vertex);
    gl.AttachShader(program, fragment);
    engine.linkProgram(program);
    gl.DeleteShader(vertex);
    gl.DeleteShader(fragment);

    var vertex_buffer: gl.uint = undefined;
    gl.CreateBuffers(1, (&vertex_buffer)[0..1]);
    defer gl.DeleteBuffers(1, (&vertex_buffer)[0..1]);
    gl.NamedBufferData(vertex_buffer, vertex_data.len * @sizeOf(f32), &vertex_data, gl.STATIC_DRAW);

    var vao: gl.uint = undefined;
    gl.CreateVertexArrays(1, (&vao)[0..1]);
    defer gl.DeleteVertexArrays(1, (&vao)[0..1]);
    gl.BindVertexArray(vao);
    gl.EnableVertexAttribArray(0);
    gl.VertexAttribPointer(0, 2, gl.FLOAT, gl.FALSE, 0, 0);
    gl.VertexArrayVertexBuffer(vao, 0, vertex_buffer, 0, 2 * @sizeOf(f32));

    // zlinter-disable-next-line declaration_naming
    const iResolution = gl.GetUniformLocation(program, "iResolution");
    // zlinter-disable-next-line declaration_naming
    const iTimeLoc = gl.GetUniformLocation(program, "iTime");

    gl.Disable(gl.CULL_FACE);

    // Wait for the user to close the window.
    while (!window.shouldClose()) {
        glfw.pollEvents();

        gl.ClearColor(1, 0, 1, 1);
        gl.Clear(gl.COLOR_BUFFER_BIT);
        gl.UseProgram(program);
        gl.BindVertexArray(vao);
        gl.Uniform2f(iResolution, @floatFromInt(w), @floatFromInt(h));
        iTime = @as(f32, @floatFromInt(@divTrunc(clock.now(init.io).toMilliseconds() - start_time.toMilliseconds(), 1_000_000))) / 1000.0;
        gl.Uniform1f(iTimeLoc, iTime);
        gl.DrawArrays(gl.TRIANGLE_STRIP, 0, 4);

        window.swapBuffers();
        if (power_save > 0) {
            try std.Io.sleep(init.io, .fromNanoseconds(@intCast(power_save * 1_000_000)), .real); // in microseconds
        }
    }
}
