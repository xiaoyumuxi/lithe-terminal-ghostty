const std = @import("std");

pub fn build(b: *std.Build) void {
    const packages = b.addSystemCommand(&.{ "bash", "scripts/build.sh" });
    packages.addPassthruArgs();
    b.step("release", "Build and package all targets (or those after --)").dependOn(&packages.step);
    const tests = b.addSystemCommand(&.{ "bash", "tests/zig.sh" });
    b.step("test", "Run native Zig tests using the downloaded macOS SDK").dependOn(&tests.step);
}
