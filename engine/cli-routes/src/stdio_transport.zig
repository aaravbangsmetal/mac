//! Engine-worker transport for a user-selected CLI. A transport has one owner.
//! Run pending I/O in a cancellable task and join it before closing the child.

const std = @import("std");
const LineBuffer = @import("cli_event.zig").LineBuffer;

pub const StdioTransport = struct {
    const max_request_bytes = 256 * 1024;

    io: std.Io,
    child: std.process.Child,
    lines: LineBuffer = .{},

    /// Start only the explicitly selected executable and pass only its route
    /// environment. Nothing is resolved from an ambient PATH or run in a shell.
    pub fn startCodex(
        io: std.Io,
        executable: []const u8,
        cwd: std.process.Child.Cwd,
        environ: *const std.process.Environ.Map,
    ) (std.process.SpawnError || error{InvalidExecutable})!StdioTransport {
        if (!std.fs.path.isAbsolute(executable) or std.mem.indexOfScalar(u8, executable, 0) != null) {
            return error.InvalidExecutable;
        }
        return spawn(io, &.{ executable, "app-server", "--listen", "stdio://" }, cwd, environ);
    }

    fn spawn(
        io: std.Io,
        argv: []const []const u8,
        cwd: std.process.Child.Cwd,
        environ: *const std.process.Environ.Map,
    ) std.process.SpawnError!StdioTransport {
        const child = try std.process.spawn(io, .{
            .argv = argv,
            .cwd = cwd,
            .environ_map = environ,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        return .{ .io = io, .child = child };
    }

    pub fn deinit(self: *StdioTransport, alloc: std.mem.Allocator) void {
        self.child.kill(self.io);
        self.lines.deinit(alloc);
    }

    /// Codecs supply one encoded message without a newline.
    pub fn send(self: *StdioTransport, message: []const u8) !void {
        if (message.len == 0 or message.len > max_request_bytes or
            std.mem.indexOfAny(u8, message, "\r\n") != null)
        {
            return error.InvalidFrame;
        }
        const input = self.child.stdin orelse return error.Closed;
        try input.writeStreamingAll(self.io, message);
        try input.writeStreamingAll(self.io, "\n");
    }

    /// Read a complete frame. EOF in the middle of a frame is a wire error.
    /// The caller owns the returned line and should stop the route on any error.
    pub fn receive(self: *StdioTransport, alloc: std.mem.Allocator) !?[]u8 {
        const output = self.child.stdout orelse return error.Closed;
        var chunk: [8192]u8 = undefined;
        while (true) {
            if (try self.lines.nextLine(alloc)) |line| return line;
            const count = output.readStreaming(self.io, &.{&chunk}) catch |err| switch (err) {
                error.EndOfStream => {
                    if (self.lines.pendingLen() != 0) return error.TruncatedFrame;
                    return null;
                },
                else => return err,
            };
            try self.lines.append(alloc, chunk[0..count]);
        }
    }
};

test "stdio transport checks frames and round trips separate messages" {
    const alloc = std.testing.allocator;
    var environ = std.process.Environ.Map.init(alloc);
    defer environ.deinit();
    var transport = try StdioTransport.spawn(std.testing.io, &.{"/bin/cat"}, .inherit, &environ);
    defer transport.deinit(alloc);

    try std.testing.expectError(error.InvalidFrame, transport.send("{}\n{}"));
    try std.testing.expectError(error.InvalidFrame, transport.send(""));
    for ([_][]const u8{ "{\"id\":1}", "{\"id\":2}" }) |message| {
        try transport.send(message);
        const line = (try transport.receive(alloc)) orelse return error.UnexpectedEndOfStream;
        defer alloc.free(line);
        try std.testing.expectEqualStrings(message, line);
    }
}

test "stdio transport refuses relative executables" {
    var environ = std.process.Environ.Map.init(std.testing.allocator);
    defer environ.deinit();
    try std.testing.expectError(
        error.InvalidExecutable,
        StdioTransport.startCodex(std.testing.io, "codex", .inherit, &environ),
    );
}
