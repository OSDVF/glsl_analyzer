const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");

const util = @import("util.zig");
const lsp = @import("lsp.zig");
const rpc = @import("jsonrpc.zig");
const Response = rpc.Response;
const Request = rpc.Request;

const Workspace = @import("Workspace.zig");
const cli = @import("cli.zig");
const analysis = @import("analysis.zig");
const parse = @import("parse.zig");
const websocket = if (build_options.has_websocket) @import("websocket");

pub const std_options: std.Options = .{
    .log_level = .debug,
};

fn enableDevelopmentMode(io: std.Io, stderr_target: []const u8) !void {
    if (builtin.target.os.tag == .linux) {
        // redirect stderr to the build root
        const new_stderr = try std.Io.Dir.cwd().createFile(io, stderr_target, .{ .truncate = true });
        if (std.c.dup2(new_stderr.handle, 2) == -1) return error.RedirectFailed;
        new_stderr.close(io);
    } else {
        std.log.warn("development mode not available on {s}", .{@tagName(builtin.target.os.tag)});
        return error.UnsupportedPlatform;
    }
}

pub fn main(init: std.process.Init) !u8 {
    const allocator = init.gpa;
    var state: State = undefined;
    return run(init.io, allocator, &state, try cli.Arguments.parse(init.io, init.minimal.args, allocator));
}

/// Modified to take arguments in a parameter instead of from the command line and to also support state injection
pub fn run(io: std.Io, allocator: std.mem.Allocator, state: *State, args: cli.Arguments) !u8 {
    if (args.dev_mode) |stderr_target| {
        if (enableDevelopmentMode(io, stderr_target)) {
            std.debug.print("\x1b[2J", .{}); // clear screen
            std.log.info("entered development mode '{s}'", .{stderr_target});
        } else |err| {
            std.log.warn("couldn't enable development mode: {s}", .{@errorName(err)});
        }
    }

    if (args.format_file) |path| {
        const source = std.Io.Dir.cwd().readFileAllocOptions(io, path, allocator, .limited(1 << 30), .of(u8), 0) catch |err| {
            std.log.err("could not open '{s}': {s}", .{ path, @errorName(err) });
            return err;
        };
        defer allocator.free(source);

        var ignored: std.ArrayList(parse.Token) = .empty;
        defer ignored.deinit(allocator);

        var diagnostics: std.ArrayList(parse.Diagnostic) = .empty;
        defer diagnostics.deinit(allocator);

        var tree = try parse.parse(allocator, source, .{
            .ignored = &ignored,
            .diagnostics = &diagnostics,
        });
        defer tree.deinit(allocator);

        if (diagnostics.items.len != 0) {
            var stderr_buffer: [4096]u8 = undefined;
            var stderr_writer = std.Io.File.stderr().writer(io, &stderr_buffer);
            for (diagnostics.items) |diagnostic| {
                const position = diagnostic.span.position(source);
                try stderr_writer.interface.print(
                    "{s}:{}:{}: {s}\n",
                    .{ path, position.line + 1, position.character + 1, diagnostic.message },
                );
            }
            try stderr_writer.interface.flush();
            return 1;
        }

        var stdout_buffer: [4096]u8 = undefined;
        var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buffer);
        try @import("format.zig").format(tree, source, &stdout_writer.interface, .{
            .ignored = ignored.items,
        });
        try stdout_writer.interface.flush();

        return 0;
    }

    if (args.parse_file) |path| {
        const source = std.Io.Dir.cwd().readFileAllocOptions(io, path, allocator, .limited(1 << 30), .of(u8), 0) catch |err| {
            std.log.err("could not open '{s}': {s}", .{ path, @errorName(err) });
            return err;
        };
        defer allocator.free(source);

        var diagnostics: std.ArrayList(parse.Diagnostic) = .empty;
        defer diagnostics.deinit(allocator);

        var ignored: std.ArrayList(parse.Token) = .empty;
        defer ignored.deinit(allocator);

        var tree = try parse.parse(allocator, source, .{ .diagnostics = &diagnostics, .ignored = &ignored });
        defer tree.deinit(allocator);

        if (args.print_ast) {
            var stdout_buffer: [4096]u8 = undefined;
            var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buffer);
            try stdout_writer.interface.print("{}", .{tree.format(source)});
            try stdout_writer.interface.flush();
        }

        if (diagnostics.items.len != 0) {
            var stderr_buffer: [4096]u8 = undefined;
            var stderr_writer = std.Io.File.stderr().writer(io, &stderr_buffer);
            for (diagnostics.items) |diagnostic| {
                const position = diagnostic.span.position(source);
                try stderr_writer.interface.print(
                    "{s}:{}:{}: {s}\n",
                    .{ path, position.line + 1, position.character + 1, diagnostic.message },
                );
            }
            try stderr_writer.interface.flush();
            return 1;
        }

        return 0;
    }

    var channel: Channel = switch (args.channel) {
        .stdio => .{ .stdio = .{
            .stdout = std.Io.File.stdout(),
            .stdin = std.Io.File.stdin(),
        } },
        .socket => |port| blk: {
            if (builtin.target.os.tag == .wasi) {
                return error.UnsupportedPlatform;
            }

            const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);

            var server = try address.listen(io, .{});
            defer server.deinit(io);

            const connection = try server.accept(io);
            std.log.info("incoming connection from {}", .{connection.socket.address});
            break :blk .{ .socket = connection };
        },
        .ws => //TODO unify the logic for websocket and other channel types
        if (build_options.has_websocket) .{ .websocket = null } else {
            std.log.err("Websocket support not built in", .{});
            return 2;
        },
    };
    defer channel.close(io);

    var writer_buffer: [4096]u8 = undefined;
    var channel_writer = ChannelWriter{
        .channel = &channel,
        .io = io,
        .writer = .{ .vtable = &ChannelWriter.vtable, .buffer = &writer_buffer },
    };
    state.* = State{
        .allocator = allocator,
        .channel = &channel,
        .channel_writer = &channel_writer.writer,
        .workspace = try Workspace.init(io, allocator, args.scheme),
        .allow_reinit = args.allow_reinit,
    };
    defer state.deinit();
    if (channel != .websocket) {
        var reader_buffer: [4096]u8 = undefined;
        var channel_reader = ChannelReader{
            .channel = &channel,
            .io = io,
            .reader = .{ .vtable = &ChannelReader.vtable, .buffer = &reader_buffer, .seek = 0, .end = 0 },
        };
        const reader = &channel_reader.reader;

        var header_buffer: [1024]u8 = undefined;
        var header_stream = std.Io.Writer.fixed(&header_buffer);

        var content_buffer: std.ArrayList(u8) = .empty;
        defer content_buffer.deinit(allocator);

        var parse_arena = std.heap.ArenaAllocator.init(allocator);
        defer parse_arena.deinit();

        const max_content_length = 4 << 20; // 4MB

        outer: while (state.running) {
            defer _ = parse_arena.reset(.retain_capacity);

            // read headers
            const headers = blk: {
                header_stream.end = 0;
                while (!std.mem.endsWith(u8, header_buffer[0..header_stream.end], "\r\n\r\n")) {
                    _ = reader.streamDelimiter(&header_stream, '\n') catch |err| {
                        if (err == error.EndOfStream) break :outer;
                        return err;
                    };
                    try header_stream.writeByte('\n');
                }
                break :blk try parseHeaders(header_buffer[0..header_stream.end]);
            };

            // read content
            const contents = blk: {
                if (headers.content_length > max_content_length) return error.MessageTooLong;
                try content_buffer.resize(allocator, headers.content_length);
                _ = reader.readSliceAll(content_buffer.items) catch |err| switch (err) {
                    error.EndOfStream => return error.UnexpectedEof,
                    else => return err,
                };
                break :blk content_buffer.items;
            };

            // parse message(s)
            var message = blk: {
                var scanner = std.json.Scanner.initCompleteInput(parse_arena.allocator(), contents);
                defer scanner.deinit();

                var diagnostics = std.json.Diagnostics{};
                scanner.enableDiagnostics(&diagnostics);

                break :blk std.json.parseFromTokenSourceLeaky(
                    rpc.Message(Request),
                    parse_arena.allocator(),
                    &scanner,
                    .{ .allocate = .alloc_if_needed },
                ) catch |err| {
                    logJsonError(@errorName(err), diagnostics, contents);
                    state.fail(.null, .{ .code = .parse_error, .message = @errorName(err) }) catch {};
                    continue;
                };
            };

            state.handleMessage(&message) catch |err| switch (err) {
                error.Failure => continue,
                else => return err,
            };
        }
    } else if (build_options.has_websocket) {
        var server = try websocket.Server(struct {
            conn: *websocket.Conn,
            parse_arena: std.heap.ArenaAllocator,
            state: *State,

            pub fn init(_: *websocket.Handshake, conn: *websocket.Conn, context: struct { *State, *Channel }) !@This() {
                context[1].websocket = conn;
                return @This(){
                    .conn = conn,
                    .state = context[0],
                    .parse_arena = std.heap.ArenaAllocator.init(context[0].allocator),
                };
            }

            pub fn clientMessage(self: *@This(), ws_message: []const u8) !void {
                defer _ = self.parse_arena.reset(.retain_capacity);
                if (self.state.running == false) return error.Closed;

                // no headers, the length is already included in the websocket protocol

                // parse message(s)
                var message = blk: {
                    var scanner = std.json.Scanner.initCompleteInput(self.parse_arena.allocator(), ws_message); //TODO fragmentation
                    defer scanner.deinit();

                    var diagnostics = std.json.Diagnostics{};
                    scanner.enableDiagnostics(&diagnostics);

                    break :blk std.json.parseFromTokenSourceLeaky(
                        rpc.Message(Request),
                        self.parse_arena.allocator(),
                        &scanner,
                        .{ .allocate = .alloc_if_needed },
                    ) catch |err| {
                        logJsonError(@errorName(err), diagnostics, ws_message);
                        self.state.fail(.null, .{ .code = .parse_error, .message = @errorName(err) }) catch {};
                        return;
                    };
                };

                self.state.handleMessage(&message) catch |err| switch (err) {
                    error.Failure => return,
                    else => {
                        std.log.err("Message handler error: {}", .{err});
                    },
                };
            }

            pub fn clientClose(self: *@This(), _: anytype) !void {
                self.parse_arena.deinit();
            }
        }).init(io, allocator, websocket.Config{ .port = args.channel.ws });

        try server.listen(.{ state, &channel });
        // NOTE: websocket server will run until the main thread is killed or the connection is closed (the threads are detached)
    } else {
        unreachable;
    }
    return 0;
}

fn logJsonError(err: []const u8, diagnostics: std.json.Diagnostics, bytes: []const u8) void {
    std.log.err("{}:{}: {s}: \"{}\"", .{
        diagnostics.getLine(),
        diagnostics.getColumn(),
        err,
        std.zig.fmtString(util.getJsonErrorContext(diagnostics, bytes)),
    });
}

const HeaderValues = struct {
    content_length: u32,
    mime_type: []const u8,
};

fn parseHeaders(bytes: []const u8) !HeaderValues {
    var content_length: ?u32 = null;
    var mime_type: []const u8 = "application/vscode-jsonrpc; charset=utf-8";

    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trimEnd(u8, line, &std.ascii.whitespace);
        if (trimmed.len == 0) continue;

        const colon = std.mem.indexOfScalar(u8, trimmed, ':') orelse return error.InvalidHeader;

        const name = trimmed[0..colon];
        const value = std.mem.trim(u8, trimmed[colon + 1 ..], &std.ascii.whitespace);

        if (std.ascii.eqlIgnoreCase(name, "Content-Length")) {
            content_length = try std.fmt.parseInt(u32, value, 10);
        } else if (std.ascii.eqlIgnoreCase(name, "Content-Type")) {
            mime_type = value;
        }
    }

    return HeaderValues{
        .content_length = content_length orelse return error.MissingContentLength,
        .mime_type = mime_type,
    };
}

pub const Channel = union(enum) {
    stdio: struct {
        stdin: std.Io.File,
        stdout: std.Io.File,
    },
    socket: std.Io.net.Stream,
    websocket: if (build_options.has_websocket) ?*websocket.Conn else void,

    pub fn close(self: *Channel, io: std.Io) void {
        switch (self.*) {
            .stdio => {},
            .socket => |stream| stream.close(io),
            .websocket => |conn| if (build_options.has_websocket) if (conn) |c| c.close(.{}) catch {} else std.log.warn("attempted to close a null websocket connection", .{}) else unreachable,
        }
    }

    pub const WriteError = error{WriteFailed};

    fn writeAll(self: *Channel, io: std.Io, bytes: []const u8) WriteError!void {
        switch (self.*) {
            .stdio => |stdio| stdio.stdout.writeStreamingAll(io, bytes) catch return error.WriteFailed,
            .socket => |stream| {
                var w = stream.writer(io, &.{});
                w.interface.writeAll(bytes) catch return error.WriteFailed;
                w.interface.flush() catch return error.WriteFailed;
            },
            .websocket => |conn| if (build_options.has_websocket) if (conn) |c|
                c.write(bytes) catch return error.WriteFailed
            else {
                std.log.warn("attempted to write to a null websocket connection", .{});
            } else unreachable,
        }
    }

    pub const ReadError = error{ReadFailed};

    fn readSome(self: *Channel, io: std.Io, buffer: []u8) ReadError!usize {
        switch (self.*) {
            .stdio => |stdio| return stdio.stdin.readStreaming(io, &.{buffer}) catch return error.ReadFailed,
            .socket => |stream| {
                var bufs = [1][]u8{buffer};
                return stream.read(io, &bufs) catch return error.ReadFailed;
            },
            .websocket => |conn| if (build_options.has_websocket) if (conn) |c| {
                var bufs = [1][]u8{buffer};
                return c.stream.read(io, &bufs) catch return error.ReadFailed;
            } else {
                std.log.warn("attempted to read from a null websocket connection", .{});
                return 0;
            } else unreachable,
        }
    }
};

/// Buffered writer interface over `Channel`.
const ChannelWriter = struct {
    channel: *Channel,
    io: std.Io,
    writer: std.Io.Writer,

    const vtable: std.Io.Writer.VTable = .{ .drain = drain };

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *ChannelWriter = @fieldParentPtr("writer", w);
        if (w.end > 0) {
            self.channel.writeAll(self.io, w.buffer[0..w.end]) catch return error.WriteFailed;
            w.end = 0;
        }
        var total: usize = 0;
        if (data.len > 0) {
            for (data[0 .. data.len - 1]) |bytes| {
                self.channel.writeAll(self.io, bytes) catch return error.WriteFailed;
                total += bytes.len;
            }
            const last = data[data.len - 1];
            var i: usize = 0;
            while (i < splat) : (i += 1) {
                self.channel.writeAll(self.io, last) catch return error.WriteFailed;
                total += last.len;
            }
        }
        return total;
    }
};

/// Buffered reader interface over `Channel`.
const ChannelReader = struct {
    channel: *Channel,
    io: std.Io,
    reader: std.Io.Reader,

    const vtable: std.Io.Reader.VTable = .{ .stream = stream };

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *ChannelReader = @fieldParentPtr("reader", r);
        var buffer: [4096]u8 = undefined;
        const dest = limit.slice(&buffer);
        if (dest.len == 0) return 0;
        const n = self.channel.readSome(self.io, dest) catch return error.ReadFailed;
        try w.writeAll(dest[0..n]);
        return n;
    }
};

pub const State = struct {
    allocator: std.mem.Allocator,

    channel: *Channel,
    channel_writer: *std.Io.Writer,
    running: bool = true,
    initialized: bool = false,
    allow_reinit: bool = false,
    parent_pid: ?c_int = null,
    workspace: Workspace,

    pub fn deinit(self: *State) void {
        self.workspace.deinit();
    }

    pub fn stop(self: *State) void {
        self.running = false;
        switch (self.channel.*) {
            .websocket => |conn| if (build_options.has_websocket) {
                if (conn) |c| {
                    c.close(.{ .code = 1001, .reason = "server shutting down" }) catch |err| {
                        std.log.err("error closing websocket connection: {}", .{err});
                    };
                }
            } else unreachable,
            else => {},
        }
    }

    fn handleMessage(self: *State, message: *rpc.Message(Request)) !void {
        switch (message.*) {
            .single => |*request| try self.dispatchRequest(request),
            .batch => |batch| try self.dispatchBatch(batch),
        }
    }

    fn dispatchBatch(self: *State, requests: []Request) !void {
        for (requests) |*request| try self.dispatchRequest(request);
    }

    fn dispatchRequest(self: *State, request: *Request) !void {
        if (!std.mem.eql(u8, request.jsonrpc, "2.0"))
            return self.fail(request.id, .{
                .code = .invalid_request,
                .message = "invalid jsonrpc version",
            });

        std.log.debug("method: \"{}\"", .{std.zig.fmtString(request.method)});

        if (!self.initialized and !std.mem.eql(u8, request.method, "initialize") and !self.allow_reinit)
            return self.fail(request.id, .{
                .code = .server_not_initialized,
                .message = "server has not been initialized",
            });

        inline for (Dispatch.methods) |method| {
            if (std.mem.eql(u8, request.method, method)) {
                try @field(Dispatch, method)(self, request);
                break;
            }
        } else {
            return self.fail(request.id, .{
                .code = .method_not_found,
                .message = request.method,
            });
        }
    }

    const SendError = error{ WriteFailed, SystemResources };

    fn sendResponse(self: *State, response: *const Response) SendError!void {
        const format_options = std.json.Stringify.Options{
            .emit_null_optional_fields = false,
        };

        // send the message to the client
        switch (self.channel.*) {
            .websocket => |conn| if (build_options.has_websocket) {
                if (conn) |c| {
                    const str = std.json.Stringify.valueAlloc(self.allocator, response, format_options) catch return SendError.SystemResources;
                    defer self.allocator.free(str);
                    c.write(str) catch return SendError.WriteFailed; //TODO something more specific
                } else {
                    std.log.warn("attempted to write to a null websocket connection", .{});
                }
            } else unreachable,
            else => {
                const writer = self.channel_writer;
                const str = std.json.Stringify.valueAlloc(self.allocator, response, format_options) catch return SendError.SystemResources;
                defer self.allocator.free(str);
                writer.print("Content-Length: {}\r\n\r\n", .{str.len}) catch return SendError.WriteFailed;
                writer.writeAll(str) catch return SendError.WriteFailed;
                writer.flush() catch return SendError.WriteFailed;
            },
        }
    }

    pub fn fail(
        self: *State,
        id: Request.Id,
        err: lsp.Error,
    ) (error{Failure} || SendError) {
        try self.sendResponse(&.{ .id = id, .result = .{ .failure = err } });
        return error.Failure;
    }

    pub fn success(self: *State, id: Request.Id, data: anytype) !void {
        const bytes = try std.json.Stringify.valueAlloc(self.allocator, data, .{ .emit_null_optional_fields = false });
        defer self.allocator.free(bytes);
        try self.sendResponse(&Response{ .id = id, .result = .{ .success = .{ .raw = bytes } } });
    }
};



pub const Dispatch = struct {
    pub const methods = [_][]const u8{
        "initialize",
        "initialized",
        "shutdown",
        "textDocument/didOpen",
        "textDocument/didClose",
        "textDocument/didSave",
        "textDocument/didChange",
        "textDocument/diagnostic",
        "textDocument/completion",
        "textDocument/hover",
        "textDocument/formatting",
        "textDocument/definition",
    };

    fn parseParams(comptime T: type, state: *State, request: *Request) !std.json.Parsed(T) {
        return std.json.parseFromValue(T, state.allocator, request.params, .{
            .ignore_unknown_fields = true,
        });
    }

    fn getDocumentOrFail(
        state: *State,
        request: *Request,
        id: lsp.TextDocumentIdentifier,
    ) !*Workspace.Document {
        return try state.workspace.getDocument(id) orelse state.fail(request.id, .{
            .code = .invalid_params,
            .message = "document not found",
        });
    }

    pub const InitializeParams = struct {
        processId: ?c_int = null,
        clientInfo: ?struct {
            name: []const u8,
            version: ?[]const u8 = null,
        } = null,
        capabilities: lsp.ClientCapabilities,
    };

    pub fn initialize(state: *State, request: *Request) !void {
        if (state.initialized and !state.allow_reinit) {
            return state.fail(request.id, .{
                .code = .invalid_request,
                .message = "server already initialized",
            });
        }

        const params = try parseParams(InitializeParams, state, request);
        defer params.deinit();

        try state.success(request.id, .{
            .capabilities = .{ .completionProvider = .{
                .triggerCharacters = .{"."},
                .completionItem = .{
                    .labelDetailsSupport = true,
                    .documentationFormat = "markdown",
                },
            }, .textDocumentSync = .{
                .openClose = true,
                .change = @intFromEnum(lsp.TextDocumentSyncKind.incremental),
                .willSave = false,
                .willSaveWaitUntil = false,
                .save = .{ .includeText = false },
            }, .hoverProvider = true, .documentFormattingProvider = true, .definitionProvider = true, .diagnosticProvider = .{
                .identifier = "glsl_analyzer",
                .interFileDependencies = false,
                .workspaceDiagnostics = false,
            } },
            .serverInfo = .{ .name = "glsl_analyzer" },
        });

        state.initialized = true;
        state.parent_pid = state.parent_pid orelse params.value.processId;
    }

    pub fn shutdown(state: *State, request: *Request) !void {
        state.running = false;
        try state.success(request.id, null);
    }

    pub fn initialized(state: *State, request: *Request) !void {
        _ = request;
        _ = state;
        return;
    }

    pub const DidOpenParams = struct {
        textDocument: lsp.TextDocumentItem,
    };

    pub fn @"textDocument/didOpen"(state: *State, request: *Request) !void {
        const params = try parseParams(DidOpenParams, state, request);
        defer params.deinit();

        const document = &params.value.textDocument;
        std.log.debug("opened: {s} : {s} : {} : {}", .{
            document.uri,
            document.languageId,
            document.version,
            document.text.len,
        });

        const file = try state.workspace.getOrCreateDocument(document.versioned());
        try file.replaceAll(document.text);

        return;
    }

    pub const DidCloseParams = struct {
        textDocument: lsp.TextDocumentIdentifier,
    };

    pub fn @"textDocument/didClose"(state: *State, request: *Request) !void {
        const params = try parseParams(DidCloseParams, state, request);
        defer params.deinit();
        std.log.debug("closed: {s}", .{params.value.textDocument.uri});
        return;
    }

    pub const DidSaveParams = struct {
        textDocument: lsp.TextDocumentIdentifier,
        text: ?[]const u8 = null,
    };

    pub fn @"textDocument/didSave"(state: *State, request: *Request) !void {
        const params = try parseParams(DidSaveParams, state, request);
        defer params.deinit();

        std.log.debug("saved: {s} : {?}", .{
            params.value.textDocument.uri,
            if (params.value.text) |text| text.len else null,
        });

        return;
    }

    pub const DidChangeParams = struct {
        textDocument: lsp.VersionedTextDocumentIdentifier,
        contentChanges: []const lsp.TextDocumentContentChangeEvent,
    };

    pub fn @"textDocument/didChange"(state: *State, request: *Request) !void {
        const params = try parseParams(DidChangeParams, state, request);
        defer params.deinit();

        std.log.debug("didChange: {s}", .{params.value.textDocument.uri});
        const file = try state.workspace.getOrCreateDocument(params.value.textDocument);

        for (params.value.contentChanges) |change| {
            if (change.range) |range| {
                try file.replace(range, change.text);
            } else {
                try file.replaceAll(change.text);
            }
        }

        file.version = params.value.textDocument.version;
    }

    pub const DiagnosticParams = struct {
        textDocument: lsp.TextDocumentIdentifier,
    };

    pub fn @"textDocument/diagnostic"(state: *State, request: *Request) !void {
        const params = try parseParams(DiagnosticParams, state, request);
        defer params.deinit();

        std.log.debug("diagnostic: {s}", .{params.value.textDocument.uri});
        var file = try state.workspace.getOrLoadDocument(params.value.textDocument);

        const tree = try file.parseTree();
        const diagnostics = try state.allocator.alloc(lsp.Diagnostic, tree.diagnostics.len);
        defer state.allocator.free(diagnostics);
        for (tree.diagnostics, diagnostics) |source, *dest| {
            dest.* = .{
                .range = source.span.range(file.source()),
                .message = source.message,
            };
        }
        try state.success(request.id, .{ .kind = "full", .items = diagnostics });
    }

    pub const CompletionParams = struct {
        textDocument: lsp.TextDocumentIdentifier,
        position: lsp.Position,
    };

    pub fn @"textDocument/completion"(state: *State, request: *Request) !void {
        const params = try parseParams(CompletionParams, state, request);
        defer params.deinit();

        std.log.debug("complete: {} {s}", .{ params.value.position, params.value.textDocument.uri });

        const document = try getDocumentOrFail(state, request, params.value.textDocument);

        var completions: std.ArrayList(lsp.CompletionItem) = .empty;
        defer completions.deinit(state.allocator);

        var symbol_arena = std.heap.ArenaAllocator.init(state.allocator);
        defer symbol_arena.deinit();

        const token = try document.tokenBeforeCursor(params.value.position);

        const parsed = try document.parseTree();
        if (token != null and parsed.tree.tag(token.?) == .comment) {
            // don't give completions in comments
            return state.success(request.id, null);
        }

        try completionsAtToken(
            state,
            document,
            token,
            &completions,
            symbol_arena.allocator(),
            .{ .ignore_current = true },
        );

        try state.success(request.id, completions.items);
    }

    fn completionsAtToken(
        state: *State,
        document: *Workspace.Document,
        start_token: ?u32,
        completions: *std.ArrayList(lsp.CompletionItem),
        arena: std.mem.Allocator,
        options: struct { ignore_current: bool },
    ) !void {
        var has_fields = false;

        var symbols: std.ArrayList(analysis.Reference) = .empty;

        if (start_token) |token| {
            try analysis.visibleFields(arena, document, token, &symbols);
            has_fields = symbols.items.len != 0;

            if (!has_fields) try analysis.visibleSymbols(arena, document, token, &symbols);

            try completions.ensureUnusedCapacity(arena, symbols.items.len);

            for (symbols.items) |symbol| {
                if (options.ignore_current and symbol.document == document and symbol.node == token) {
                    continue;
                }

                const parsed: *const Workspace.Document.CompleteParseTree = try symbol.document.parseTree();

                const symbol_type = try analysis.typeOf(symbol);

                const type_signature = if (symbol_type) |typ|
                    try std.fmt.allocPrint(arena, "{}", .{
                        typ.format(parsed.tree, symbol.document.source()),
                    })
                else if (parsed.tree.tag(symbol.node) == .preprocessor) blk: {
                    const span = symbol.span();
                    break :blk symbol.document.source()[span.start..span.end];
                } else null;

                try completions.append(arena, .{
                    .label = symbol.name(),
                    .labelDetails = .{
                        .description = type_signature,
                    },
                    .detail = type_signature,
                    .kind = switch (parsed.tree.tag(symbol.parent_declaration)) {
                        .struct_specifier => .class,
                        .function_declaration => .function,
                        .preprocessor => .constant,
                        else => blk: {
                            if (parsed.tree.parent(symbol.parent_declaration)) |grandparent| {
                                if (parsed.tree.tag(grandparent) == .field_declaration_list) {
                                    break :blk .field;
                                }
                            }
                            break :blk .variable;
                        },
                    },
                });
            }
        }

        if (!has_fields) {
            try completions.appendSlice(arena, state.workspace.builtin_completions);
        }
    }

    pub const HoverParams = struct {
        textDocument: lsp.TextDocumentIdentifier,
        position: lsp.Position,
    };

    pub fn @"textDocument/hover"(state: *State, request: *Request) !void {
        const params = try parseParams(HoverParams, state, request);
        defer params.deinit();

        std.log.debug("hover: {} {s}", .{ params.value.position, params.value.textDocument.uri });

        const document = try getDocumentOrFail(state, request, params.value.textDocument);
        const parsed = try document.parseTree();

        const token = try document.identifierUnderCursor(params.value.position) orelse {
            return state.success(request.id, null);
        };

        if (parsed.tree.tag(token) != .identifier) {
            return state.success(request.id, null);
        }

        const token_span = parsed.tree.token(token);
        const token_text = document.source()[token_span.start..token_span.end];

        var completions: std.ArrayList(lsp.CompletionItem) = .empty;
        defer completions.deinit(state.allocator);

        var symbol_arena = std.heap.ArenaAllocator.init(state.allocator);
        defer symbol_arena.deinit();

        try completionsAtToken(
            state,
            document,
            token,
            &completions,
            symbol_arena.allocator(),
            .{ .ignore_current = false },
        );

        // group completions by their documentation.
        const group_allocator = symbol_arena.allocator();
        var groups: std.array_hash_map.String(std.ArrayListUnmanaged(*const lsp.CompletionItem)) = .empty;
        defer groups.deinit(group_allocator);

        for (completions.items) |*completion| {
            if (!std.mem.eql(u8, completion.label, token_text)) continue;

            const documentation_string = if (completion.documentation) |markup| markup.value else "";

            const result = try groups.getOrPut(group_allocator, documentation_string);
            if (!result.found_existing) result.value_ptr.* = .empty;
            try result.value_ptr.append(symbol_arena.allocator(), completion);
        }

        var text: std.Io.Writer.Allocating = .init(group_allocator);
        defer text.deinit();

        for (groups.keys(), groups.values()) |description, group| {
            if (text.written().len != 0) {
                try text.writer.writeAll("\n\n---\n\n");
            }

            if (group.items.len != 0) {
                try text.writer.writeAll("```glsl\n");
                for (group.items) |completion| {
                    if (completion.detail) |detail| {
                        try text.writer.print("{s}\n", .{detail});
                    } else {
                        try text.writer.print("{s}\n", .{completion.label});
                    }
                }
                try text.writer.writeAll("```\n");
            }

            if (description.len != 0) {
                if (group.items.len != 0) try text.writer.writeAll("\n");
                try text.writer.writeAll(description);
            }
        }

        if (text.written().len == 0) {
            return state.success(request.id, null);
        }

        try state.success(request.id, .{
            .contents = lsp.MarkupContent{
                .kind = .markdown,
                .value = text.written(),
            },
        });
    }

    const FormattingParams = struct {
        textDocument: lsp.TextDocumentIdentifier,
        options: struct {
            tabSize: u32 = 4,
            insertSpaces: bool = true,
        },
    };

    pub fn @"textDocument/formatting"(state: *State, request: *Request) !void {
        const params = try parseParams(FormattingParams, state, request);
        defer params.deinit();
        std.log.debug("format: {s}", .{params.value.textDocument.uri});

        const document = try state.workspace.getOrLoadDocument(params.value.textDocument);
        const parsed = try document.parseTree();

        var buffer: std.Io.Writer.Allocating = .init(state.allocator);
        defer buffer.deinit();

        try @import("format.zig").format(
            parsed.tree,
            document.contents.items,
            &buffer.writer,
            .{ .ignored = parsed.ignored, .tab_size = params.value.options.tabSize },
        );

        try state.success(request.id, .{
            .{
                .range = document.wholeRange(),
                .newText = buffer.written(),
            },
        });
    }

    const DefinitionParams = struct {
        textDocument: lsp.TextDocumentIdentifier,
        position: lsp.Position,
    };

    pub fn @"textDocument/definition"(state: *State, request: *Request) !void {
        const params = try parseParams(DefinitionParams, state, request);
        defer params.deinit();
        std.log.debug("goto definition: {} {s}", .{
            params.value.position,
            params.value.textDocument.uri,
        });

        const document = try state.workspace.getOrLoadDocument(params.value.textDocument);
        const source_node = try document.identifierUnderCursor(params.value.position) orelse {
            std.log.debug("no node under cursor", .{});
            return state.success(request.id, null);
        };

        var references: std.ArrayList(analysis.Reference) = .empty;
        defer references.deinit(state.allocator);

        var arena = std.heap.ArenaAllocator.init(state.allocator);
        defer arena.deinit();
        try analysis.findDefinition(arena.allocator(), document, source_node, &references);

        if (references.items.len == 0) {
            std.log.debug("could not find definition", .{});
            return state.success(request.id, null);
        }

        const locations = try state.allocator.alloc(lsp.Location, references.items.len);
        defer state.allocator.free(locations);

        for (references.items, locations) |reference, *location| {
            location.* = .{
                .uri = reference.document.uri,
                .range = try reference.document.nodeRange(reference.node),
            };
        }

        try state.success(request.id, locations);
    }
};

test {
    std.testing.refAllDeclsRecursive(@This());
    std.testing.refAllDeclsRecursive(@import("Workspace.zig"));
    std.testing.refAllDeclsRecursive(@import("Document.zig"));
    std.testing.refAllDeclsRecursive(@import("parse.zig"));
    std.testing.refAllDeclsRecursive(@import("format.zig"));
    std.testing.refAllDeclsRecursive(@import("analysis.zig"));
    std.testing.refAllDeclsRecursive(@import("syntax.zig"));
}
