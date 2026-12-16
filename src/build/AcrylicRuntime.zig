//! Stage the pinned Microsoft helper through a host Zig tool, without a shell.
const std = @import("std");
pub fn hostTool(b: *std.Build) *std.Build.Step.Compile {
    return b.addExecutable(.{
        .name = "stage-acrylic",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/build/stage_acrylic.zig"),
            .target = b.graph.host,
            .optimize = .safe,
        }),
    });
}

pub fn artifact(b: *std.Build, target: std.Build.ResolvedTarget) std.Build.LazyPath {
    const arch = switch (target.result.cpu.arch) {
        .x86_64 => "x64",
        .aarch64 => "arm64",
        else => @panic("Acrylic helper requires x64 or ARM64"),
    };
    const run = b.addRunArtifact(hostTool(b));
    run.addFileArg(b.path("dist/windows/acrylic-runtime.json"));
    run.addArg(arch);
    run.addDirectoryArg(b.graph.path(.global_cache, "noctty-acrylic"));
    const dll = run.addOutputFileArg("TerminalThemeHelpers.dll");
    run.addArg(if (b.graph.system_package_mode) "offline" else "online");
    return dll;
}

pub fn install(b: *std.Build, target: std.Build.ResolvedTarget) void {
    b.getInstallStep().dependOn(&b.addInstallBinFile(artifact(b, target), "TerminalThemeHelpers.dll").step);
}
