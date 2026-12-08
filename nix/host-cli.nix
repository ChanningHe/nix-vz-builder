# Builds the Objective-C host CLI with stdenv's clang and signs it with the
# virtualization entitlement inside the build, so the flake output is
# directly usable as an external builder program — no Xcode, no Swift
# toolchain, no manual codesign, no /usr/local.
{ lib
, stdenv
, rcodesign
}:

stdenv.mkDerivation {
  pname = "nix-vz-builder";
  version = "0.1.0";

  # Only the sources and entitlements affect this build; narrowing the
  # source keeps README/guest/test edits from triggering a recompile (and
  # avoids dragging .git into the store).
  src = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [ ../Sources ../vz.entitlements ];
  };

  nativeBuildInputs = [ rcodesign ];

  buildPhase = ''
    runHook preBuild
    $CC -fobjc-arc -O2 -Wall -Wextra -Werror \
      -framework Foundation -framework Virtualization \
      -o nix-vz-builder \
      Sources/nix-vz-builder/*.m
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    install -D nix-vz-builder $out/bin/nix-vz-builder
    runHook postInstall
  '';

  # Re-sign with the virtualization entitlement; must run after fixupPhase,
  # which would otherwise strip/re-sign and drop the entitlement.
  postFixup = ''
    rcodesign sign \
      --entitlements-xml-path ${../vz.entitlements} \
      $out/bin/nix-vz-builder
  '';

  meta = {
    description = "Native Linux builder for Nix on macOS (Virtualization.framework external builder)";
    license = lib.licenses.mit;
    platforms = [ "aarch64-darwin" ];
    mainProgram = "nix-vz-builder";
  };
}
