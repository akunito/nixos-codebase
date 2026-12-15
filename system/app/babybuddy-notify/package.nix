# babybuddy-notify (AINF-578 phase 6): host step of the Baby Buddy digest / feed-gap alert, + shared tgcommon; unit
# tests in checkPhase (a fake docker on PATH). Build alone with:
#   nix build --impure --expr 'let f = builtins.getFlake (toString ./.); pkgs = f.inputs.nixpkgs.legacyPackages.x86_64-linux; in pkgs.callPackage ./system/app/babybuddy-notify/package.nix {}'
{ lib, stdenvNoCC, makeWrapper, python3 }:

stdenvNoCC.mkDerivation {
  pname = "babybuddy-notify";
  version = "0.1";
  src = lib.fileset.toSource {
    root = ./..;
    fileset = lib.fileset.unions [ ./. ../tgcommon.py ];
  };
  nativeBuildInputs = [ makeWrapper python3 ];
  doCheck = true;
  checkPhase = ''
    runHook preCheck
    (cd babybuddy-notify/tests && PYTHONPATH=..:../.. python3 -m unittest discover -s . -v)
    runHook postCheck
  '';
  installPhase = ''
    runHook preInstall
    mkdir -p $out/lib/babybuddy-notify $out/bin
    cp babybuddy-notify/notify.py tgcommon.py $out/lib/babybuddy-notify/
    makeWrapper ${python3}/bin/python3 $out/bin/babybuddy-notify \
      --add-flags "$out/lib/babybuddy-notify/notify.py" \
      --set PYTHONPATH "$out/lib/babybuddy-notify"
    runHook postInstall
  '';
}
