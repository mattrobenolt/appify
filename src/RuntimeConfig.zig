const std = @import("std");
const Io = std.Io;
const json = std.json;

const Config = @import("bundle.zig").Config;

const RuntimeConfig = @This();

/// Shell command for an app that runs a program on the target machine.
command: ?[]const u8 = null,
/// Bundle-relative executable for a standalone app. The runtime resolves it
/// against the app's Resources directory so the app can be moved.
exe: ?[]const u8 = null,
/// Escaped arguments that follow `exe`.
args: ?[]const u8 = null,
title: []const u8,
cwd: ?[]const u8 = null,
width: ?u32 = null,
height: ?u32 = null,

pub fn init(config: *const Config, exe: ?[]const u8) RuntimeConfig {
    return .{
        .command = if (exe == null) config.command else null,
        .exe = exe,
        .args = config.args,
        .title = config.name,
        .cwd = config.cwd,
        .width = config.width,
        .height = config.height,
    };
}

pub fn write(self: *const RuntimeConfig, writer: *Io.Writer) !void {
    var s: json.Stringify = .{
        .writer = writer,
        .options = .{ .whitespace = .indent_2 },
    };
    try s.write(self);
}
