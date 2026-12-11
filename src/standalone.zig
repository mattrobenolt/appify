//! Standalone bundles: copy a self-contained executable into the app.
//!
//! "Standalone" here means the Mach-O links only system libraries. The app
//! ships the program; everything it shells out to (git, rg, a shell) belongs
//! to the user, or to whatever package manager installs the app.
//!
//! Third-party libraries are refused rather than rewritten. Rewriting install
//! names and re-signing each binary is a separate feature; doing it by halves
//! produces an app that dies on launch with no output.

const std = @import("std");
const Io = std.Io;
const fs = std.fs;
const mem = std.mem;
const Allocator = mem.Allocator;

/// Libraries the target machine always has. Anything else is a dependency the
/// app would have to carry.
const system_prefixes = [_][]const u8{
    "/usr/lib/",
    "/System/Library/",
    "/Library/Apple/",
};

pub const Check = union(enum) {
    ok,
    wrapper_script,
    not_macho,
    external_libs: []const []const u8,
};

/// Resolve `command` to an absolute path. A bare name is looked up in `PATH`;
/// a path is resolved against the working directory. Symlinks are followed so
/// the copy is the real binary, not a Homebrew or Nix redirect.
pub fn resolve(io: Io, gpa: Allocator, path_env: ?[]const u8, command: []const u8) ![:0]u8 {
    const cwd = Io.Dir.cwd();
    if (mem.findScalar(u8, command, '/') != null) {
        return cwd.realPathFileAlloc(io, command, gpa);
    }

    const path = path_env orelse return error.FileNotFound;
    var dirs = mem.splitScalar(u8, path, ':');
    while (dirs.next()) |dir| {
        if (dir.len == 0) continue;
        var candidate_buf: [fs.max_path_bytes]u8 = undefined;
        const candidate = mem.print(&candidate_buf, "{s}/{s}", .{ dir, command }) catch continue;
        cwd.access(io, candidate, .{}) catch continue;
        return cwd.realPathFileAlloc(io, candidate, gpa);
    }
    return error.FileNotFound;
}

/// Decide whether `path` can ship as-is. `gpa` owns every returned slice.
pub fn check(io: Io, gpa: Allocator, path: []const u8) !Check {
    const file = try Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);

    var read_buf: [64]u8 = undefined;
    var file_reader: Io.File.Reader = .init(file, io, &read_buf);
    const magic = file_reader.interface.take(4) catch |err| switch (err) {
        error.EndOfStream => return .not_macho,
        else => return err,
    };
    if (mem.eql(u8, magic[0..2], "#!")) return .wrapper_script;
    if (!isMachO(magic[0..4].*)) return .not_macho;

    const run = std.process.run(gpa, io, .{
        .argv = &.{ "otool", "-L", path },
    }) catch |err| switch (err) {
        error.FileNotFound => return error.OtoolUnavailable,
        else => return err,
    };
    defer gpa.free(run.stdout);
    defer gpa.free(run.stderr);
    if (!run.term.success()) return error.OtoolFailed;

    var external: std.ArrayList([]const u8) = .empty;
    var lines = mem.splitScalar(u8, run.stdout, '\n');
    // The first line is the file being inspected.
    _ = lines.next();
    while (lines.next()) |line| {
        const trimmed = mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        const end = mem.findAny(u8, trimmed, " \t") orelse trimmed.len;
        const dep = trimmed[0..end];
        // Dependency lines start with a path or an @-prefixed install name.
        // Architecture headers and prose do not.
        if (dep[0] != '/' and dep[0] != '@') continue;
        if (isSystemLib(dep)) continue;
        try external.append(gpa, try gpa.dupe(u8, dep));
    }

    if (external.items.len == 0) return .ok;
    return .{ .external_libs = try external.toOwnedSlice(gpa) };
}

/// Copy `source` to `Resources/bin` and return its bundle-relative path,
/// written into `out`. `out` must have room for "bin/" plus a file name.
pub fn install(io: Io, resources_dir: Io.Dir, source: []const u8, out: []u8) ![]const u8 {
    const basename = fs.path.basename(source);
    if (basename.len == 0 or mem.eql(u8, basename, ".") or mem.eql(u8, basename, "..")) {
        return error.InvalidFileName;
    }

    try resources_dir.createDirPath(io, "bin");

    var resources_buf: [fs.max_path_bytes]u8 = undefined;
    const resources_len = try resources_dir.realPath(io, &resources_buf);

    var dest_buf: [fs.max_path_bytes]u8 = undefined;
    const dest = try mem.print(&dest_buf, "{s}/bin/{s}", .{
        resources_buf[0..resources_len],
        basename,
    });

    // An executable bit is all the program needs; the app is not sandboxed and
    // does not care about group or other permissions.
    try Io.Dir.copyFileAbsolute(source, dest, io, .{
        .permissions = Io.File.Permissions.fromMode(0o755),
    });

    return mem.print(out, "bin/{s}", .{basename});
}

fn isMachO(magic: [4]u8) bool {
    // Thin (both endiannesses) and fat. The host slice is what matters; otool
    // reads the same slice.
    const be = mem.readInt(u32, &magic, .big);
    return switch (be) {
        0xfeedface, 0xfeedfacf, 0xcefaedfe, 0xcffaedfe, 0xcafebabe, 0xbebafeca => true,
        else => false,
    };
}

fn isSystemLib(path: []const u8) bool {
    for (system_prefixes) |prefix| {
        if (mem.startsWith(u8, path, prefix)) return true;
    }
    return false;
}

test "mach-o magics" {
    const testing = std.testing;
    try testing.expect(isMachO(.{ 0xcf, 0xfa, 0xed, 0xfe })); // 64-bit little endian
    try testing.expect(isMachO(.{ 0xfe, 0xed, 0xfa, 0xcf })); // 64-bit big endian
    try testing.expect(isMachO(.{ 0xca, 0xfe, 0xba, 0xbe })); // fat
    try testing.expect(!isMachO(.{ '#', '!', '/', 'b' })); // script
    try testing.expect(!isMachO(.{ 'P', 'K', 3, 4 })); // zip
}

test "system libraries are the only allowed dependencies" {
    const testing = std.testing;
    try testing.expect(isSystemLib("/usr/lib/libSystem.B.dylib"));
    try testing.expect(isSystemLib("/System/Library/Frameworks/CoreFoundation.framework/Versions/A/CoreFoundation"));
    try testing.expect(isSystemLib("/Library/Apple/System/Library/Frameworks/Foo.framework/Foo"));
    try testing.expect(!isSystemLib("@rpath/libssl.4.dylib"));
    try testing.expect(!isSystemLib("/opt/homebrew/opt/openssl@4/lib/libssl.4.dylib"));
    try testing.expect(!isSystemLib("/nix/store/abc-libfoo/lib/libfoo.dylib"));
}
