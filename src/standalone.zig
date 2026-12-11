//! Standalone bundles: copy a program and its non-system libraries into the app.
//!
//! The program goes to `Contents/Resources/bin` and third-party libraries to
//! `Contents/Resources/lib`. Load commands are rewritten to
//! `@executable_path/../lib/<name>`, and every modified Mach-O is re-signed
//! ad-hoc. `install_name_tool` invalidates the embedded signature, and on arm64
//! the kernel refuses to run the result without a fresh one.
//!
//! What this does not carry: wrapper scripts, frameworks, language runtimes
//! (Python, Node), and libraries a program loads at run time with dlopen.
//! Those fail here instead of breaking on another machine.

const std = @import("std");
const Io = std.Io;
const fs = std.fs;
const mem = std.mem;
const macho = std.macho;
const Allocator = mem.Allocator;

/// Libraries every Mac already has. Anything else is copied into the app.
const system_prefixes = [_][]const u8{
    "/usr/lib/",
    "/System/Library/",
    "/Library/Apple/",
};

pub const Result = union(enum) {
    ok,
    fail: []const u8,
};

const Diag = struct {
    gpa: Allocator,
    message: ?[]const u8 = null,

    fn fail(self: *Diag, comptime fmt: []const u8, args: anytype) error{BundlingFailed} {
        self.message = self.gpa.print(fmt, args) catch null;
        return error.BundlingFailed;
    }
};

const MachO = struct {
    id: ?[]const u8 = null,
    deps: []const []const u8 = &.{},
    rpaths: []const []const u8 = &.{},
};

const Change = struct { old: []const u8, new: []const u8 };

/// One Mach-O file in the bundle and the load commands to rewrite.
const Planned = struct {
    path: []const u8,
    changes: []const Change = &.{},
    /// An existing rpath to replace, so `@rpath` references resolve beside the
    /// executable. `old` empty means add the rpath.
    rpath: ?Change = null,
    /// A universal binary was reduced to arm64 and needs a fresh signature.
    thinned: bool = false,
};

const Node = struct {
    /// Where the file lives on this machine; relative paths resolve here.
    host_path: []const u8,
    name: []const u8,
    planned: usize,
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

/// Copy `source` and its dependencies into the app at `app_path`.
pub fn embed(io: Io, gpa: Allocator, app_path: []const u8, source: []const u8) !Result {
    var diag: Diag = .{ .gpa = gpa };
    install(io, gpa, &diag, app_path, source) catch |err| switch (err) {
        error.BundlingFailed => return .{ .fail = diag.message orelse "standalone bundling failed" },
        else => return err,
    };
    return .ok;
}

fn install(io: Io, gpa: Allocator, diag: *Diag, app_path: []const u8, source: []const u8) !void {
    try classify(io, diag, source);

    const main_name = fs.path.basename(source);
    if (main_name.len == 0) return diag.fail("standalone: {s} has no file name", .{source});

    var app_dir = try Io.Dir.cwd().openDir(io, app_path, .{});
    defer app_dir.close(io);
    var contents = try app_dir.openDir(io, "Contents", .{});
    defer contents.close(io);
    var resources = try contents.openDir(io, "Resources", .{});
    defer resources.close(io);

    var resources_buf: [fs.max_path_bytes]u8 = undefined;
    const resources_len = try resources.realPath(io, &resources_buf);
    const resources_path = resources_buf[0..resources_len];

    // Libraries live beside the executable: every reference can then use
    // @loader_path without growing the load commands, which install_name_tool
    // cannot do without header padding.
    try resources.createDirPath(io, "bin");

    const main_bundle = try fs.path.join(gpa, &.{ resources_path, "bin", main_name });
    const main_thinned = try copyThin(io, gpa, diag, source, main_bundle);

    var planned: std.ArrayList(Planned) = .empty;
    var queue: std.ArrayList(Node) = .empty;
    // Real path to the name used in the bundle.
    var by_real: std.StringHashMapUnmanaged([]const u8) = .empty;
    // Name used in the bundle to the real path that claimed it.
    var by_name: std.StringHashMapUnmanaged([]const u8) = .empty;

    try planned.append(gpa, .{ .path = main_bundle, .thinned = main_thinned });
    try queue.append(gpa, .{ .host_path = source, .name = main_name, .planned = 0 });

    while (queue.items.len > 0) {
        const node = queue.orderedRemove(0);
        const bundle_path = planned.items[node.planned].path;
        const info = readMachO(io, gpa, bundle_path) catch |err| switch (err) {
            error.InvalidMachO => return diag.fail(
                "standalone: {s} is not a 64-bit Mach-O, or its load commands are corrupt",
                .{bundle_path},
            ),
            else => return err,
        };

        var changes: std.ArrayList(Change) = .empty;
        var uses_rpath = false;
        for (info.deps) |dep| {
            if (mem.find(u8, dep, ".framework/") != null) {
                return diag.fail(
                    "standalone: {s} depends on {s}; frameworks are not supported",
                    .{ node.host_path, dep },
                );
            }

            const resolved = try resolveDep(io, gpa, diag, dep, node.host_path, source, info.rpaths) orelse continue;

            // An @rpath can land on a system library. Point at it directly
            // instead of copying something the target already has.
            if (isSystemLib(resolved)) {
                if (!mem.eql(u8, dep, resolved)) {
                    try changes.append(gpa, .{ .old = dep, .new = resolved });
                }
                continue;
            }

            const is_rpath = mem.startsWith(u8, dep, "@rpath/");
            if (by_real.get(resolved)) |existing| {
                if (is_rpath and mem.eql(u8, dep["@rpath/".len..], existing)) {
                    uses_rpath = true;
                } else {
                    try addChange(gpa, &changes, dep, existing);
                }
                continue;
            }

            // A library referenced through @rpath keeps its relative path, so
            // the load command does not change at all. Everything else moves
            // beside the executable under its file name.
            const relative = if (is_rpath)
                safeRelative(dep["@rpath/".len..]) orelse fs.path.basename(dep)
            else
                fs.path.basename(dep);
            const name = relative;
            if (name.len == 0) {
                return diag.fail("standalone: cannot name the library {s} needed by {s}", .{ dep, node.host_path });
            }
            if (by_name.get(name)) |other| {
                return diag.fail(
                    "standalone: {s} and {s} would both be bundled as {s}",
                    .{ other, resolved, name },
                );
            }

            if (fs.path.dirname(relative)) |dir| {
                try resources.createDirPath(io, try fs.path.join(gpa, &.{ "bin", dir }));
            }
            const lib_bundle = try fs.path.join(gpa, &.{ resources_path, "bin", relative });
            const thinned = try copyThin(io, gpa, diag, resolved, lib_bundle);

            try by_real.put(gpa, resolved, relative);
            try by_name.put(gpa, relative, resolved);
            if (is_rpath and mem.eql(u8, dep["@rpath/".len..], relative)) {
                uses_rpath = true;
            } else {
                try addChange(gpa, &changes, dep, relative);
            }

            try planned.append(gpa, .{ .path = lib_bundle, .thinned = thinned });
            try queue.append(gpa, .{ .host_path = resolved, .name = name, .planned = planned.items.len - 1 });
        }

        planned.items[node.planned].changes = try changes.toOwnedSlice(gpa);
        if (uses_rpath) {
            planned.items[node.planned].rpath = try rpathFor(gpa, info.rpaths);
        }
    }

    for (planned.items) |item| {
        const changed = item.changes.len > 0 or item.rpath != null;
        if (changed) try rewrite(io, gpa, diag, item);
        if (changed or item.thinned) try sign(io, gpa, diag, item.path);
    }
}

/// Refuse files that cannot ship before anything is copied.
fn classify(io: Io, diag: *Diag, path: []const u8) !void {
    const file = Io.Dir.openFileAbsolute(io, path, .{}) catch |err| {
        return diag.fail("standalone: cannot open {s}: {s}", .{ path, @errorName(err) });
    };
    defer file.close(io);

    var buffer: [64]u8 = undefined;
    var file_reader: Io.File.Reader = .init(file, io, &buffer);
    const head = file_reader.interface.take(4) catch |err| switch (err) {
        error.EndOfStream => return diag.fail("standalone: {s} is empty", .{path}),
        else => return err,
    };

    if (mem.eql(u8, head[0..2], "#!")) {
        return diag.fail(
            "standalone: {s} is a wrapper script; bundle the binary it execs, or use a static build",
            .{path},
        );
    }
    if (!isMachO(head[0..4].*)) {
        return diag.fail("standalone: {s} is not a Mach-O executable", .{path});
    }
}

/// Read the load commands that decide what a binary needs.
fn readMachO(io: Io, gpa: Allocator, path: []const u8) !MachO {
    const file = try Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);

    var buffer: [1024]u8 = undefined;
    var file_reader: Io.File.Reader = .init(file, io, &buffer);
    const reader = &file_reader.interface;

    var header_bytes: [@sizeOf(macho.mach_header_64)]u8 = undefined;
    try reader.readSliceAll(&header_bytes);
    const header: macho.mach_header_64 = @as(*align(1) const macho.mach_header_64, @ptrCast(&header_bytes)).*;
    if (header.magic != macho.MH_MAGIC_64) return error.InvalidMachO;
    // A corrupt size would otherwise ask for an enormous allocation.
    if (header.sizeofcmds > 16 * 1024 * 1024) return error.InvalidMachO;

    const commands = try gpa.alloc(u8, header.sizeofcmds);
    defer gpa.free(commands);
    try reader.readSliceAll(commands);

    var iterator = try macho.LoadCommandIterator.init(&header, commands);
    var deps: std.ArrayList([]const u8) = .empty;
    var rpaths: std.ArrayList([]const u8) = .empty;
    var id: ?[]const u8 = null;

    while (try iterator.next()) |lc| {
        switch (lc.hdr.cmd) {
            .LOAD_DYLIB,
            .LOAD_WEAK_DYLIB,
            .REEXPORT_DYLIB,
            .LAZY_LOAD_DYLIB,
            .LOAD_UPWARD_DYLIB,
            => try deps.append(gpa, try gpa.dupe(u8, lc.getDylibPathName())),
            .ID_DYLIB => id = try gpa.dupe(u8, lc.getDylibPathName()),
            .RPATH => try rpaths.append(gpa, try gpa.dupe(u8, lc.getRpathPathName())),
            else => {},
        }
    }

    return .{
        .id = id,
        .deps = try deps.toOwnedSlice(gpa),
        .rpaths = try rpaths.toOwnedSlice(gpa),
    };
}

/// Copy one Mach-O, thinning a universal binary to its arm64 slice.
/// Returns true when the copy was thinned and its signature must be replaced.
fn copyThin(io: Io, gpa: Allocator, diag: *Diag, source: []const u8, dest: []const u8) !bool {
    const archs = try capture(io, gpa, diag, &.{ "lipo", "-archs", source });
    const list = mem.trim(u8, archs, " \n\r\t");

    if (!hasArm64(list)) {
        return diag.fail("standalone: {s} has no arm64 slice ({s})", .{ source, list });
    }

    if (mem.findScalar(u8, list, ' ') != null) {
        Io.Dir.deleteFileAbsolute(io, dest) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        try runTool(io, gpa, diag, &.{ "lipo", "-thin", "arm64", "-output", dest, source }, source);
        try makeExecutable(io, dest);
        return true;
    }

    try Io.Dir.copyFileAbsolute(source, dest, io, .{
        .permissions = Io.File.Permissions.fromMode(0o755),
    });
    return false;
}

/// Resolve one install name to a real path, or null for a system library.
fn resolveDep(
    io: Io,
    gpa: Allocator,
    diag: *Diag,
    dep: []const u8,
    client_path: []const u8,
    main_path: []const u8,
    rpaths: []const []const u8,
) !?[]const u8 {
    if (dep.len == 0) return null;
    if (isSystemLib(dep)) return null;

    const client_dir = fs.path.dirname(client_path) orelse ".";
    const main_dir = fs.path.dirname(main_path) orelse ".";

    if (dep[0] == '/') {
        const resolved = try realpathIfExists(io, gpa, dep);
        if (resolved) |path| return path;
        return diag.fail("standalone: {s} is missing (needed by {s})", .{ dep, client_path });
    }

    if (mem.startsWith(u8, dep, "@loader_path/")) {
        const joined = try fs.path.join(gpa, &.{ client_dir, dep["@loader_path/".len..] });
        const resolved = try realpathIfExists(io, gpa, joined);
        if (resolved) |path| return path;
        return diag.fail("standalone: {s} is missing (needed by {s})", .{ joined, client_path });
    }

    if (mem.startsWith(u8, dep, "@executable_path/")) {
        const joined = try fs.path.join(gpa, &.{ main_dir, dep["@executable_path/".len..] });
        const resolved = try realpathIfExists(io, gpa, joined);
        if (resolved) |path| return path;
        return diag.fail("standalone: {s} is missing (needed by {s})", .{ joined, client_path });
    }

    if (mem.startsWith(u8, dep, "@rpath/")) {
        const rest = dep["@rpath/".len..];
        var tried: std.ArrayList([]const u8) = .empty;
        for (rpaths) |entry| {
            const base = expandRpath(gpa, entry, client_dir, main_dir) catch continue;
            const joined = try fs.path.join(gpa, &.{ base, rest });
            if (try realpathIfExists(io, gpa, joined)) |resolved| return resolved;
            try tried.append(gpa, joined);
        }
        const list = try mem.join(gpa, ", ", tried.items);
        return diag.fail(
            "standalone: cannot resolve {s} for {s}; tried {s}",
            .{ dep, client_path, list },
        );
    }

    return diag.fail("standalone: {s} uses an unsupported install name {s}", .{ client_path, dep });
}

fn expandRpath(gpa: Allocator, entry: []const u8, loader_dir: []const u8, exec_dir: []const u8) ![]const u8 {
    if (mem.eql(u8, entry, "@loader_path")) return gpa.dupe(u8, loader_dir);
    if (mem.startsWith(u8, entry, "@loader_path/")) {
        return fs.path.join(gpa, &.{ loader_dir, entry["@loader_path/".len..] });
    }
    if (mem.eql(u8, entry, "@executable_path")) return gpa.dupe(u8, exec_dir);
    if (mem.startsWith(u8, entry, "@executable_path/")) {
        return fs.path.join(gpa, &.{ exec_dir, entry["@executable_path/".len..] });
    }
    if (entry.len > 0 and entry[0] == '/') return gpa.dupe(u8, entry);
    return error.UnsupportedRpath;
}

fn realpathIfExists(io: Io, gpa: Allocator, path: []const u8) !?[]const u8 {
    Io.Dir.cwd().access(io, path, .{}) catch return null;
    const resolved = try Io.Dir.realPathFileAbsoluteAlloc(io, path, gpa);
    return resolved;
}

fn rewrite(io: Io, gpa: Allocator, diag: *Diag, item: Planned) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);

    try argv.append(gpa, "install_name_tool");
    for (item.changes) |change| {
        try argv.appendSlice(gpa, &.{ "-change", change.old, change.new });
    }
    if (item.rpath) |rpath| {
        if (rpath.old.len == 0) {
            try argv.appendSlice(gpa, &.{ "-add_rpath", rpath.new });
        } else {
            try argv.appendSlice(gpa, &.{ "-rpath", rpath.old, rpath.new });
        }
    }
    try argv.append(gpa, item.path);

    try runTool(io, gpa, diag, argv.items, item.path);
}

fn sign(io: Io, gpa: Allocator, diag: *Diag, path: []const u8) !void {
    try runTool(io, gpa, diag, &.{ "codesign", "--force", "--sign", "-", path }, path);
}

fn runTool(io: Io, gpa: Allocator, diag: *Diag, argv: []const []const u8, subject: []const u8) !void {
    const result = std.process.run(gpa, io, .{ .argv = argv }) catch |err| {
        return diag.fail("standalone: cannot run {s}: {s}", .{ argv[0], @errorName(err) });
    };
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    if (!result.term.success()) {
        return diag.fail(
            "standalone: {s} failed for {s}: {s}",
            .{ argv[0], subject, mem.trim(u8, result.stderr, " \n\t\r") },
        );
    }
}

fn capture(io: Io, gpa: Allocator, diag: *Diag, argv: []const []const u8) ![]const u8 {
    const result = std.process.run(gpa, io, .{ .argv = argv }) catch |err| {
        return diag.fail("standalone: cannot run {s}: {s}", .{ argv[0], @errorName(err) });
    };
    defer gpa.free(result.stderr);
    if (!result.term.success()) {
        return diag.fail(
            "standalone: {s} failed: {s}",
            .{ argv[0], mem.trim(u8, result.stderr, " \n\t\r") },
        );
    }
    return result.stdout;
}

fn makeExecutable(io: Io, path: []const u8) !void {
    const file = try Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    try file.setPermissions(io, Io.File.Permissions.fromMode(0o755));
}

/// Point a load command at a library that sits beside the binary. Adding a
/// change only when the text differs keeps it short enough to fit.
fn addChange(gpa: Allocator, changes: *std.ArrayList(Change), old: []const u8, name: []const u8) !void {
    const new = try newRef(gpa, name);
    if (mem.eql(u8, old, new)) return;
    try changes.append(gpa, .{ .old = old, .new = new });
}

fn newRef(gpa: Allocator, name: []const u8) ![]const u8 {
    return gpa.print("@loader_path/{s}", .{name});
}

/// A path relative to the executable directory, or null when it could escape
/// that directory. `..` would land outside the bundle.
fn safeRelative(rest: []const u8) ?[]const u8 {
    if (rest.len == 0 or fs.path.isAbsolute(rest)) return null;
    var parts = mem.splitScalar(u8, rest, '/');
    while (parts.next()) |part| {
        if (mem.eql(u8, part, "..")) return null;
    }
    return rest;
}

/// Pick the rpath to replace so `@rpath` keep resolving after relocation.
fn rpathFor(gpa: Allocator, rpaths: []const []const u8) !?Change {
    for (rpaths) |entry| {
        if (mem.eql(u8, entry, "@loader_path")) return null;
    }
    if (rpaths.len == 0) {
        return .{ .old = "", .new = try gpa.dupe(u8, "@loader_path") };
    }
    return .{ .old = rpaths[0], .new = try gpa.dupe(u8, "@loader_path") };
}

fn hasArm64(list: []const u8) bool {
    var archs = mem.tokenizeAny(u8, list, " \t\r\n");
    while (archs.next()) |arch| {
        if (mem.eql(u8, arch, "arm64")) return true;
    }
    return false;
}

fn isMachO(magic: [4]u8) bool {
    // Thin (both endiannesses) and fat. Only the host slice matters; the copy
    // is thinned before it is parsed.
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

test "system libraries are not bundled" {
    const testing = std.testing;
    try testing.expect(isSystemLib("/usr/lib/libSystem.B.dylib"));
    try testing.expect(isSystemLib("/System/Library/Frameworks/CoreFoundation.framework/Versions/A/CoreFoundation"));
    try testing.expect(isSystemLib("/Library/Apple/System/Library/Frameworks/Foo.framework/Foo"));
    try testing.expect(!isSystemLib("@rpath/libssl.4.dylib"));
    try testing.expect(!isSystemLib("/opt/homebrew/opt/openssl@4/lib/libssl.4.dylib"));
    try testing.expect(!isSystemLib("/nix/store/abc-libfoo/lib/libfoo.dylib"));
}

test "arm64 slice detection" {
    const testing = std.testing;
    try testing.expect(hasArm64("arm64"));
    try testing.expect(hasArm64("x86_64 arm64"));
    try testing.expect(!hasArm64("x86_64"));
    try testing.expect(!hasArm64(""));
}

test "rpath expansion" {
    const testing = std.testing;
    const allocator = testing.allocator;

    const loader = try expandRpath(allocator, "@loader_path/../lib", "/app/bin", "/app/bin");
    defer allocator.free(loader);
    try testing.expectEqualStrings("/app/bin/../lib", loader);

    const exec = try expandRpath(allocator, "@executable_path/../Frameworks", "/lib", "/app/MacOS");
    defer allocator.free(exec);
    try testing.expectEqualStrings("/app/MacOS/../Frameworks", exec);

    const absolute = try expandRpath(allocator, "/opt/homebrew/lib", "/x", "/y");
    defer allocator.free(absolute);
    try testing.expectEqualStrings("/opt/homebrew/lib", absolute);

    try testing.expectError(error.UnsupportedRpath, expandRpath(allocator, "relative/lib", "/x", "/y"));
}

test "bundle library references" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const ref = try newRef(allocator, "libssl.4.dylib");
    defer allocator.free(ref);
    try testing.expectEqualStrings("@loader_path/libssl.4.dylib", ref);
}
