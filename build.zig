const std = @import("std");
const zon = @import("build.zig.zon");

const GhosttyXcFrameworkTarget = enum { native, universal };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    if (target.result.os.tag != .macos) @panic("appify macOS build only supports macOS targets.");
    const optimize = b.standardOptimizeOption(.{});

    const version_string = b.option([]const u8, "version", "version string") orelse
        zon.version;
    const version = std.SemanticVersion.parse(version_string) catch @panic("invalid version string");

    const ghostty_xcframework_target = b.option(
        GhosttyXcFrameworkTarget,
        "ghostty-xcframework-target",
        "Ghostty xcframework target (native or universal).",
    ) orelse .native;

    const exe = addAppifyExecutable(b, target, optimize, version);
    b.installArtifact(exe);

    addRunStep(b, exe);
    addTestStep(b, exe);

    const ghostty_step = addGhosttySteps(b, ghostty_xcframework_target, optimize);
    addMacosSteps(b, optimize, ghostty_step, exe);
}

fn addAppifyExecutable(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    version: std.SemanticVersion,
) *std.Build.Step.Compile {
    const options = b.addOptions();
    options.addOption(std.SemanticVersion, "version", version);

    const exe = b.addExecutable(.{
        .name = "appify",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = optimize != .debug,
        }),
    });
    exe.root_module.addOptions("build_options", options);
    return exe;
}

fn addRunStep(b: *std.Build, exe: *std.Build.Step.Compile) void {
    const run_step = b.step("run", "Run the app");

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.addPassthruArgs();
    run_cmd.step.dependOn(b.getInstallStep());
    run_step.dependOn(&run_cmd.step);
}

fn addTestStep(b: *std.Build, exe: *std.Build.Step.Compile) void {
    const exe_tests = b.addTest(.{
        .root_module = exe.root_module,
    });
    const run_exe_tests = b.addRunArtifact(exe_tests);
    run_exe_tests.addPassthruArgs();

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_exe_tests.step);
}

fn addGhosttySteps(
    b: *std.Build,
    ghostty_xcframework_target: GhosttyXcFrameworkTarget,
    optimize: std.lang.Optimize,
) *std.Build.Step {
    const ghostty_dep = b.dependency("ghostty", .{
        .@"version-string" = "0.0.0",
    });

    const ghostty_cmd = b.addSystemCommand(&.{
        "zig",
        "build",
        "-Dapp-runtime=none",
        "-Dversion-string=0.0.0",
        "-Demit-macos-app=false",
        "-Demit-xcframework=true",
        "-Di18n=false",
        b.fmt("-Doptimize={s}", .{@tagName(optimize)}),
        b.fmt("-Dxcframework-target={s}", .{@tagName(ghostty_xcframework_target)}),
    });
    ghostty_cmd.setCwd(ghostty_dep.path("."));
    ghostty_cmd.expectExitCode(0);
    // Declare the Ghostty sources so the xcframework step reruns when they change.
    ghostty_cmd.addFileInput(ghostty_dep.path("build.zig"));
    ghostty_cmd.addFileInput(ghostty_dep.path("build.zig.zon"));
    ghostty_cmd.addFileInput(ghostty_dep.path("src/config/CApi.zig"));
    ghostty_cmd.addFileInput(ghostty_dep.path("include/ghostty.h"));

    // The Xcode project reads GhosttyKit from zig-out, which is not where an
    // install step puts it when the build passes -p (goreleaser does). Copy it
    // to the fixed path Xcode already references.
    const ghostty_mirror = b.addSystemCommand(&.{
        "sh",
        "-c",
        "rm -rf zig-out/GhosttyKit.xcframework && mkdir -p zig-out && ditto \"$1\" zig-out/GhosttyKit.xcframework",
        "sh",
    });
    ghostty_mirror.setCwd(b.path("."));
    ghostty_mirror.addDirectoryArg(ghostty_dep.path("macos/GhosttyKit.xcframework"));
    ghostty_mirror.step.dependOn(&ghostty_cmd.step);

    const ghostty_step = b.step("ghostty-lib", "Build GhosttyKit.xcframework.");
    ghostty_step.dependOn(&ghostty_mirror.step);

    return &ghostty_mirror.step;
}

fn addMacosSteps(
    b: *std.Build,
    optimize: std.lang.Optimize,
    ghostty_step: *std.Build.Step,
    exe: *std.Build.Step.Compile,
) void {
    const macos_step = b.step(
        "macos",
        "Build GhosttyKit.xcframework and appify.app",
    );
    const xcodebuild_config: []const u8 = if (optimize == .debug) "Debug" else "Release";
    const xcodebuild_cmd = b.addSystemCommand(&.{
        "xcodebuild",
        "-scheme",
        "appify",
        "-configuration",
        xcodebuild_config,
        "-destination",
        "generic/platform=macOS",
    });
    // Use a build-cache output directory so Zig can skip xcodebuild when inputs are unchanged.
    const xcodebuild_output_dir = xcodebuild_cmd.addPrefixedOutputDirectoryArg(
        "CONFIGURATION_BUILD_DIR=",
        "appify-build",
    );
    xcodebuild_cmd.setCwd(b.path("macos/appify"));
    xcodebuild_cmd.step.dependOn(ghostty_step);
    xcodebuild_cmd.expectExitCode(0);
    // The framework content decides whether the app must be rebuilt.
    xcodebuild_cmd.addFileInput(b.path("zig-out/GhosttyKit.xcframework/Info.plist"));
    addRunFileInputsForDir(
        b,
        xcodebuild_cmd,
        "macos/appify",
        &.{
            ".swift",
            ".plist",
            ".xcconfig",
            ".entitlements",
            ".pbxproj",
            ".xcscheme",
            ".xcworkspacedata",
            ".strings",
            ".storyboard",
            ".xib",
            ".json",
            ".png",
            ".jpg",
            ".jpeg",
            ".pdf",
        },
    );
    macos_step.dependOn(&xcodebuild_cmd.step);

    const appify_app_dir = xcodebuild_output_dir.join(b.allocator, "appify.app") catch @panic("OOM");
    const template_cmd = b.addSystemCommand(&.{
        "tar",
        "-cf",
    });
    // Pack the built app into a tarball, then embed it via a generated Zig module.
    const template_tar = template_cmd.addOutputFileArg("appify-template.tar");
    template_cmd.addArgs(&.{"-C"});
    template_cmd.addDirectoryArg(appify_app_dir);
    template_cmd.addArg(".");
    template_cmd.step.dependOn(&xcodebuild_cmd.step);

    const template_files = b.addWriteFiles();
    _ = template_files.addCopyFile(template_tar, "appify-template.tar");
    const template_zig = template_files.add(
        "appify_template.zig",
        "pub const data = @embedFile(\"appify-template.tar\");\n",
    );
    exe.step.dependOn(&template_files.step);

    const template_module = b.addModule("template_tar", .{
        .root_source_file = template_zig,
    });
    exe.root_module.addImport("template_tar", template_module);
}

/// Declares every file under `root_path` as an input to `run` so the step
/// reruns when a source file changes. Directory inputs are not supported.
fn addRunFileInputsForDir(
    b: *std.Build,
    run: *std.Build.Step.Run,
    root_path: []const u8,
    extensions: []const []const u8,
) void {
    const io = b.graph.io;
    var dir = std.Io.Dir.cwd().openDir(io, root_path, .{ .iterate = true }) catch |err| {
        std.debug.panic("unable to open '{s}': {t}", .{ root_path, err });
    };
    defer dir.close(io);

    var walker = dir.walk(b.allocator) catch @panic("OOM");
    defer walker.deinit();

    while (true) {
        const entry = (walker.next(io) catch |err| {
            std.debug.panic("unable to walk '{s}': {t}", .{ root_path, err });
        }) orelse break;

        if (entry.kind != .file) continue;
        if (extensions.len != 0 and !hasExtension(entry.path, extensions)) continue;

        run.addFileInput(b.path(b.pathJoin(&.{ root_path, entry.path })));
    }
}

fn hasExtension(path: []const u8, extensions: []const []const u8) bool {
    for (extensions) |ext| {
        if (std.mem.endsWith(u8, path, ext)) return true;
    }
    return false;
}
