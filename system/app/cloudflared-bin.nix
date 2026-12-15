# AINF-458 (2026-10-22): eight eMudhra intermediate CA keys were compromised; cloudflared
# verifies the edge against the system pool + its own CF roots, so an unpatched connector
# accepts a forged edge cert (MITM of the connector and its token). The fix is Go's x509
# distrust (CVE-2026-111943, go >= 1.27.3 / 1.26.10): nixpkgs 25.11 builds cloudflared with
# go 1.25 (never fixed) and the locked unstable with 1.27.2. Upstream's release binary is
# static and built with go 1.27.3, so it is pinned here instead of bumping the unstable lock
# for every machine. Drop this once pkgs-unstable.cloudflared.go.version >= 1.27.3.
# Shared by the tunnel service (system/app/cloudflared.nix) and the user CLI (user/app/development/development.nix).
{ pkgs }:
pkgs.stdenvNoCC.mkDerivation rec {
  pname = "cloudflared";
  version = "2026.10.3";
  src = pkgs.fetchurl {
    url = "https://github.com/cloudflare/cloudflared/releases/download/${version}/cloudflared-linux-amd64";
    sha256 = "1c5s1pyglgrqsxqpk9ia2lgqyazqb4zhfg5zzlwa0c9hlaq80fq5";
  };
  dontUnpack = true;
  dontStrip = true;
  installPhase = "install -Dm755 $src $out/bin/cloudflared";
}
