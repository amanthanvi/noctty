{
  lib,
  stdenv,
  callPackage,
  git,
  pkg-config,
  zig_0_17,
  revision ? "dirty",
  optimize ? "Debug",
  simd ? true,
}:
stdenv.mkDerivation (finalAttrs: {
  pname = "ghostty";
  version = "0.1.0-dev";

  # We limit source like this to try and reduce the amount of rebuilds as possible
  # thus we only provide the source that is needed for the build
  #
  # NOTE: the Windows-focused fork no longer ships dist/linux. libghostty-vt
  # only needs the shared core/include/build inputs listed below.
  src = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.intersection (lib.fileset.fromSource (lib.sources.cleanSource ../.)) (
      lib.fileset.unions [
        ../images
        ../include
        ../pkg
        ../src
        ../vendor
        ../build.zig
        ../build.zig.zon
        ../build.zig.zon.nix
      ]
    );
  };

  # The flake's Zig 0.17.1 runs the packages' `zig fetch`. Passed explicitly:
  # the locked nixpkgs carries Zig only up to 0.15.2, so `callPackage` would
  # find no `zig_0_17` of its own.
  deps = callPackage ../build.zig.zon.nix {
    name = "ghostty-cache-${finalAttrs.version}";
    inherit zig_0_17;
  };

  nativeBuildInputs = [
    git
    pkg-config
    zig_0_17
  ];

  buildInputs = [];

  dontSetZigDefaultFlags = true;

  zigBuildFlags = [
    "--system"
    "${finalAttrs.deps}"
    "-Dversion-string=${finalAttrs.version}-${revision}-nix"
    "-Dcpu=baseline"
    "-Doptimize=${optimize}"
    "-Dapp-runtime=none"
    "-Demit-lib-vt=true"
    "-Dsimd=${lib.boolToString simd}"
  ];

  outputs = [
    "out"
    "dev"
  ];

  postInstall = ''
    mkdir -p "$dev/lib"
    mv "$out/lib/libghostty-vt.a" "$dev/lib"
    rm "$out/lib/libghostty-vt.so"
    mv "$out/include" "$dev"
    mv "$out/share" "$dev"

    ln -sf "$out/lib/libghostty-vt.so.0"  "$dev/lib/libghostty-vt.so"
  '';

  postFixup = ''
    substituteInPlace "$dev/share/pkgconfig/libghostty-vt.pc" \
      --replace "$out" "$dev"
    substituteInPlace "$dev/share/pkgconfig/libghostty-vt-static.pc" \
      --replace-fail "$out" "$dev"
  '';

  meta = {
    homepage = "https://github.com/amanthanvi/noctty";
    license = lib.licenses.mit;
    platforms = zig_0_17.meta.platforms;
  };
})
