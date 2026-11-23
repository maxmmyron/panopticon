const std = @import("std");

pub fn build(b: *std.Build) void {
    const exe = b.addExecutable(.{
        .name = "hotload",
        .root_module = b.createModule(.{
            .root_source_file = b.path("hotload.zig"),
            .target = b.graph.host,
        }),
    });

    b.installArtifact(exe);
}
