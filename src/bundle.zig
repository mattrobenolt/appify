//! macOS application bundle generation.
//! Creates .app directory structure with Info.plist, launcher script, and optional icon.

const std = @import("std");
const fs = std.fs;
const mem = std.mem;
const tar = std.tar;
const Io = std.Io;

const embedded_template_tar = @import("template_tar").data;

const icon = @import("icon.zig");
const PlistConfig = @import("PlistConfig.zig");
const RuntimeConfig = @import("RuntimeConfig.zig");
const standalone = @import("standalone.zig");

pub const Config = struct {
    command: []const u8,
    name: []const u8,
    output_dir: []const u8,
    bundle_id: []const u8,
    icon_path: ?[]const u8,
    cwd: ?[]const u8 = null,
    width: ?u32 = null,
    height: ?u32 = null,
    ghostty_config: ?[]const u8 = null,
    /// Absolute path of an executable to copy into the bundle.
    standalone_source: ?[]const u8 = null,
    /// Escaped arguments that follow the bundled executable.
    args: ?[]const u8 = null,

    /// Generate a complete .app bundle from the provided configuration.
    pub fn generate(self: *const Config, io: Io, root: Io.Dir) !void {
        var output_dir = try root.openDir(io, self.output_dir, .{});
        defer output_dir.close(io);

        var app_name_buf: [fs.max_name_bytes]u8 = undefined;
        const app_name_with_ext = try mem.print(&app_name_buf, "{s}.app", .{self.name});

        // Remove existing bundle if present (overwrite behavior)
        output_dir.deleteTree(io, app_name_with_ext) catch |err| {
            // Ignore error if directory doesn't exist
            if (err != error.FileNotFound) return err;
        };

        try output_dir.createDirPath(io, app_name_with_ext);
        var app_dir = try output_dir.openDir(io, app_name_with_ext, .{});
        defer app_dir.close(io);

        try extractEmbeddedTemplate(io, app_dir);

        var contents_dir = try app_dir.openDir(io, "Contents", .{});
        defer contents_dir.close(io);

        var macos_dir = try contents_dir.openDir(io, "MacOS", .{});
        defer macos_dir.close(io);

        var resources_dir = try contents_dir.openDir(io, "Resources", .{});
        defer resources_dir.close(io);

        const plist_config: PlistConfig = .{
            .executable_name = "appify",
            .bundle_id = self.bundle_id,
            .display_name = self.name,
            .has_icon = self.icon_path != null,
        };

        try writeConfig(io, contents_dir, "Info.plist", &plist_config);

        // Process icon if provided
        if (self.icon_path) |icon_path| {
            try icon.process(io, root, icon_path, resources_dir);
        }

        if (self.ghostty_config) |ghostty_config| {
            try copyGhosttyConfig(io, root, ghostty_config, resources_dir);
        }

        // The shipped program lives beside the config, not at the path it was
        // built from.
        var exe_buf: [fs.max_path_bytes]u8 = undefined;
        var exe_rel: ?[]const u8 = null;
        if (self.standalone_source) |source| {
            exe_rel = try standalone.install(io, resources_dir, source, &exe_buf);
        }

        const runtime_config: RuntimeConfig = .init(self, exe_rel);
        try writeConfig(io, resources_dir, "appify.json", &runtime_config);

        var launcher_file = try macos_dir.openFile(io, "appify", .{});
        defer launcher_file.close(io);
        try launcher_file.setPermissions(io, .fromMode(0o755));
    }
};

fn copyGhosttyConfig(
    io: Io,
    source_dir: Io.Dir,
    ghostty_config_path: []const u8,
    resources_dir: Io.Dir,
) !void {
    try source_dir.copyFile(ghostty_config_path, resources_dir, "appify.ghostty", io, .{});
}

fn writeConfig(io: Io, dir: Io.Dir, name: []const u8, config: anytype) !void {
    const file = try dir.createFile(io, name, .{});
    defer file.close(io);

    var buffer: [1024]u8 = undefined;
    var file_writer = file.writer(io, &buffer);
    const writer = &file_writer.interface;

    try config.write(writer);
    try file_writer.end();
}

fn extractEmbeddedTemplate(io: Io, dir: Io.Dir) !void {
    var reader: Io.Reader = .fixed(embedded_template_tar);
    try tar.extract(io, dir, &reader, .{});
}
