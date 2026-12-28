# Examples

Standalone projects demonstrating the retained `ghostty-vt` library APIs.
The directories starting with `c-` use the C API and the directories
starting with `zig-` use the Zig API.

Every example can be built and run using `zig build` and `zig build run`
from within the respective example directory.
Even the C API examples use the Zig build system (not the language) to
build the project.

## Running an Example

```shell-session
cd example/<dir>
zig build run
```

## Optimised Builds

`zig build` makes a Debug build, and a Debug `ghostty-vt` handles terminal
output much more slowly than an optimised one. To optimise both the example and
the library:

```shell-session
zig build run --release=fast
```

`-Doptimize=ReleaseFast` optimises only the example's own code, because the
example's `build.zig` does not pass the mode on to the library. In your own
project, pass it on:

```zig
const optimize = b.standardOptimizeOption(.{});
const ghostty = b.lazyDependency("ghostty", .{ .optimize = optimize });
```

For the CMake examples, see [dist/cmake/README.md](../dist/cmake/README.md).
