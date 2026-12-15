{ inputs, system }:
# pwndbg's venv without its flake's `packages`: that attrset also evaluates the portable/cross tarballs, which at the pinned commit use stdenv.isLinux/isDarwin (deprecation warnings on every HM eval, 2026-10-24). Same pkgs as its flake's pkgsBySystem (overlayDarwin is empty on Linux) → identical drv (pwndbg-env va7wkn3h…, checked 2026-10-24). Drop this file when pwndbg is bumped past the fix.
let
  pkgs = import inputs.pwndbg.inputs.nixpkgs {
    inherit system;
    overlays = [ (final: prev: { libffi_portable = null; }) ];
  };
  inherit (pkgs) lib;
  # uv2nix at pwndbg's locked rev (d18bc50a) reads stdenv.isDarwin/isLinux from the python scope's stdenv (pyenv.nix builds it with stdenv.override, so an overlay does not reach it); fixed upstream in 4b59abb2 (2026-08-13), but bumping uv2nix rebuilds the venv REA verified. Plain booleans on that stdenv keep the drv identical.
  pp = inputs.pwndbg.inputs.pyproject-nix;
  packages = lib.setFunctionArgs
    (args: pp.build.packages (args // { stdenv = args.stdenv // { inherit (args.stdenv.hostPlatform) isDarwin isLinux; }; }))
    (lib.functionArgs pp.build.packages);
in
(import "${inputs.pwndbg}/nix/pwndbg.nix" {
  inherit pkgs;
  inputs = inputs.pwndbg.inputs // {
    self = inputs.pwndbg;
    pyproject-nix = pp // { build = pp.build // { inherit packages; }; };
  };
  groups = [ "gdb" ];
}).meta.pwndbgVenv
