# Nginx Local Access — Tailscale-only vhosts for *.local.akunito.com
#
# Provides direct access to VPS services via Tailscale mesh, bypassing
# Cloudflare Access authentication. Each service gets a subdomain like
# grafana.local.akunito.com, accessible only from Tailscale-registered devices.
#
# Prerequisites:
#   - ACME wildcard cert for *.local.akunito.com (acmeEnable = true in profile)
#   - Cloudflare API token at /etc/secrets/cloudflare-acme
#   - A pfSense DNS host override PER SERVICE (see below)
#
# DNS IS NOT WILDCARD. The ACME *certificate* is wildcard, which is why adding a
# service here needs no cert work — but resolution does not follow. pfSense
# Unbound answers only names it has an explicit entry for, and an unlisted host
# returns NODATA (the browser shows DNS_PROBE_POSSIBLE), so a new service is
# reachable by IP and dead by name until the record exists. There is no public
# fallback: the old *.local.akunito.com A record pointed at the retired proxy
# LXC (192.168.8.102) and was deleted on 2026-09-04.
#
# The convention is one parent override carrying the rest as aliases: parent id
# 2 is `grafana` -> the VPS Tailscale IP, and every other VPS service hangs off
# it. To add one, POST an alias against that parent and apply:
#
#   curl -sk -X POST -H "x-api-key: $KEY" -H "Content-Type: application/json" \
#     -d '{"parent_id":2,"host":"<name>","domain":"local.akunito.com","descr":"..."}' \
#     https://192.168.8.1/api/v2/services/dns_resolver/host_override/alias
#   curl -sk -X POST -H "x-api-key: $KEY" -H "Content-Type: application/json" \
#     -d '{}' https://192.168.8.1/api/v2/services/dns_resolver/apply
#
# Tailnet clients resolve through the same Unbound: headscaleDnsSplit points
# *.local.akunito.com at 100.64.0.7, which is pfSense itself. One record serves
# LAN and tailnet alike.
#
# Configuration:
#   systemSettings.nginxLocalEnable = true;
#   systemSettings.nginxLocalListenAddress = "100.64.0.6"; # Tailscale IP
#   systemSettings.nginxLocalServices = {
#     grafana = { port = 3002; };
#     status  = { port = 3009; };
#   };

{ config, lib, pkgs, systemSettings, ... }:

let
  listenAddr = systemSettings.nginxLocalListenAddress or "127.0.0.1";
  services = systemSettings.nginxLocalServices or {};
  wildcardLocal = systemSettings.wildcardLocal or "local.example.com";

  # Generate a vhost for each service
  # Optional per-service attrs: https (bool), basicAuthFile (path),
  #                             maxBodySize (str), denyPaths (list of str),
  #                             root (path), rootPath (str), publicPort (int),
  #                             wellKnownDav (bool), forwardAuthGroups (list of str),
  #                             forwardAuthExempt (list of nginx location keys),
  #                             forwardAuthUserHeader (bool: backend gets tinyauth's Remote-User),
  #                             gatedAliases (attrs "/prefix/" -> host dir, gated vhosts only),
  #                             ssoLoginPath (str "/login/": the app's login page, forwardAuthUserHeader vhosts only),
  #                             forwardAuthExemptExtraConfig (str: nginx directives added to every exempt location —
  #                             they skip the gate, so this is where request guards for token-only APIs go),
  #                             proxyLocations (attrs "= /path" or "^~ /prefix/" -> { port; uri; gated?; userHeader?;
  #                             extraConfig? }: a location proxied to ANOTHER loopback service, e.g. a helper next to
  #                             the app; uri is explicit so nginx sends the normalised path, never the raw one)
  #
  # ssoLoginPath (AINF-569): with forwardAuthUserHeader the app's own login form is useless, but tinyauth sends the
  # user back to whatever URL they started from — an old /login/?next=/ tab showed Baby Buddy's form although the
  # Remote-User login had just worked (Django's LoginView renders it for authenticated users). The path 302s to
  # "/?from_sso=1"; the gated "/" logs them in. When the backend refuses the Remote-User (deactivated account) it
  # sends them to /login/?next=/%3Ffrom_sso%3D1, which carries the marker and gets the form: no redirect loop.
  # The `if … return` runs in the rewrite phase, before the gate — it serves nothing but a fixed redirect.
  #
  # gatedAliases serves a host directory under a prefix of a GATED proxy vhost, behind the same Pocket ID gate,
  # without touching the backend: Baby Buddy's /android/ = our own APK build (AINF-567). The directory is created
  # root:root 0755 by tmpfiles; whatever publishes there does it as root (scripts/babybuddy/publish-apk.sh).
  # A new location is NOT gated by default (only "/" carries gateConfig), hence the assertion below.
  #
  # wellKnownDav answers /.well-known/{caldav,carddav} in nginx with an https
  # redirect to /remote.php/dav/. Nextcloud's own .htaccess rule redirects too,
  # but Apache behind the proxy only knows plain http, so its Location is
  # http://<host>/remote.php/dav/ and DAV clients take an extra hop through the
  # port-80 vhost (measured on VPS_PROD 2026-10-22, AINF-465).
  #
  # denyPaths returns 403 for a path prefix on the Tailscale vhost only, so a
  # sensitive path stays reachable exclusively through the public Cloudflare
  # Access-protected hostname. Longest-prefix match means these win over "/".
  #
  # root serves static files instead of proxying: pass a Nix path (e.g.
  # ../docs/guides) and it is copied to the store at eval, so the content is
  # immutable and versioned with the flake. `port` is then unused. Content only
  # changes on rebuild — that is the trade for not having a mutable directory
  # on the host. See docs/guides/README.md.
  #
  # rootPath is the mutable twin: a STRING path on the host (e.g. "/var/www/baby")
  # that something else keeps up to date — a publisher timer, a deploy script.
  # Use it when the content changes far more often than the system does, so that
  # publishing a page does not mean rebuilding the VPS. Nothing about it is
  # versioned with the flake; whatever writes there owns the content, and must
  # leave it readable by nginx. See system/app/babydocs-site.nix for the pattern.
  #
  # publicPort additionally serves the SAME content over plain HTTP on
  # 127.0.0.1:<publicPort>, as a second vhost named "<name>-public". That is the
  # origin a remotely-managed Cloudflare Tunnel points at (cloudflared runs on
  # this host, see system/app/cloudflared.nix), so the site is published on a
  # real public hostname while the Tailscale vhost above keeps serving it inside
  # the tailnet. Deliberately no TLS, no ACME and no basic auth: the hop is
  # loopback-only and cloudflared terminates TLS. Only `root` services support
  # it — a proxy already has a port of its own to point the tunnel at.

  # forwardAuthGroups puts Pocket ID in front of the vhost through the local tinyauth
  # (nginxLocalTinyauth, AINF-518): only members of one of those Pocket ID groups get in;
  # the app's own login stays. forwardAuthExempt lists location keys ("= /x" or "^~ /x/",
  # never a bare prefix: "/api" also matches "/api-docs") that skip the gate and rely on the
  # app's token auth. Audit 2026-10-28 (Opus), keep these:
  #  - the subrequest must not carry X-Forwarded-Host/Uri: tinyauth then sees two auth
  #    modules (auth_request + forward-auth) and answers 400 -> nginx 500 on every request.
  #    Hence recommendedProxySettings = false on it and the headers cleared.
  #  - X-Original-URL is the literal vhost name, not $host: tinyauth picks the app ACL by
  #    hostname prefix, so a crafted Host on the default server could select another ACL.
  #  - every gated vhost gets a generated TINYAUTH_APPS_* ACL with its groups: a host with
  #    no ACL entry skips the group check and lets any whitelisted user in.
  #  - error_page only inside gated locations; denyPaths/wellKnownDav `return` run in the
  #    rewrite phase, before auth, and must stay plain 403/301.
  #  - gated vhosts cannot also set basicAuthFile: auth_basic's 401 would hit the
  #    error_page while $redirection_url is still empty.
  ta = systemSettings.nginxLocalTinyauth or {};
  taEnable = ta.enable or false;
  taPort = ta.port or 3013;
  taName = ta.name or "tinyauth-vps";
  isGated = cfg: (cfg.forwardAuthGroups or []) != [];
  gatedServices = lib.filterAttrs (_: isGated) services;

  gateConfig = ''
    auth_request /__tinyauth;
    auth_request_set $redirection_url $upstream_http_x_tinyauth_location;
    error_page 401 403 =302 $redirection_url;
  '';
  # forwardAuthUserHeader (AINF-565, Baby Buddy REVERSE_PROXY_AUTH): the backend logs the request in as the
  # Remote-User tinyauth answered with (Pocket ID preferred_username, tinyauth 5.2.0 oauth_controller.go:224; without
  # that claim tinyauth falls back to the email with "@" -> "_", l.392). A locked-out IP (django-axes) cannot SSO either.
  # Only on the gated "/" location: exempt locations bypass auth_request and send it blank.
  hasUserHeader = cfg: isGated cfg && (cfg.forwardAuthUserHeader or false);
  gateConfigUser = ''
    auth_request_set $ta_remote_user $upstream_http_remote_user;
  '';

  rootLocation = cfg: lib.recursiveUpdate (contentLocation cfg (hasUserHeader cfg)) (lib.optionalAttrs (isGated cfg) {
    extraConfig = (contentLocation cfg (hasUserHeader cfg)).extraConfig or "" + gateConfig
      + lib.optionalString (hasUserHeader cfg) gateConfigUser;
  });

  # Either kind of static root: a store path (`root`) or a host path (`rootPath`).
  staticRoot = cfg: if cfg ? root then cfg.root else cfg.rootPath;
  isStatic = cfg: (cfg ? root) || (cfg ? rootPath);

  mkPublicVhost = name: cfg:
    lib.optionalAttrs ((cfg ? publicPort) && (isStatic cfg)) {
      "${name}-public" = {
        # `listen` (not listenAddresses) because the port must be pinned too.
        listen = [ { addr = "127.0.0.1"; port = cfg.publicPort; ssl = false; } ];
        forceSSL = false;
        enableACME = false;
        default = true; # the only vhost on this port, so name it the default
        extraConfig = lib.optionalString ((cfg.maxBodySize or "") != "") ''
          client_max_body_size ${cfg.maxBodySize};
        '';
        locations."/" = {
          root = staticRoot cfg;
          extraConfig = ''
            index index.html;
          '';
        };
      };
    };

  # cfAccessPublic = { host; port; } (2026-12-08): the SAME proxy service also published through the
  # remotely-managed Cloudflare Tunnel, plain HTTP on 127.0.0.1:<port> (the tunnel's origin, TLS ends at Cloudflare).
  # Cloudflare Access is in front, and every request is checked again here by auth_request to cf-access-verify
  # (cf-access-verify.nix), which validates the Cf-Access-Jwt-Assertion JWT and answers the local user in X-Auth-User.
  # So the origin stays closed if the Access application is deleted or opened. Mirrors the tailnet vhost's "/",
  # forwardAuthExempt (the only ungated locations), proxyLocations (ALL gated here, even ones the tailnet leaves open)
  # and denyPaths; gatedAliases, ssoLoginPath, wellKnownDav and static roots are refused (assertion). Generated only
  # while cfAccessVerifyEnable is on: that flag is the kill switch for every public Access origin. A second server on
  # the listener answers 444 to any other Host. $ta_remote_user is reused as the variable so contentLocation sends it
  # as Remote-User unchanged. Remote-User reaches the backend only where the tailnet vhost sends it too.
  cfOn = systemSettings.cfAccessVerifyEnable or false;
  cfVerifyPort = systemSettings.cfAccessVerifyPort or 3020;
  hasCfPublic = cfg: cfOn && (cfg ? cfAccessPublic);
  # The JWT also travels as the CF_Authorization cookie: no Cookie at all reaches a cfAccessPublic backend (the
  # current one uses none). A backend that needs cookies would need a filter here instead.
  cfStrip = ''
    proxy_set_header X-Auth-User "";
    proxy_set_header Cf-Access-Jwt-Assertion "";
    proxy_set_header Cookie "";
  '';
  cfGate = userHeader: cfStrip + ''
    auth_request /__cfaccess;
  '' + lib.optionalString userHeader ''
    auth_request_set $ta_remote_user $upstream_http_x_auth_user;
  '';
  uriGuard = ''
    if ($request_uri ~ "^[^?]*(%|/\.|//)") { return 403; }
  '';

  mkCfPublicVhost = name: cfg: let
    listen = [ { addr = "127.0.0.1"; port = cfg.cfAccessPublic.port; ssl = false; } ];
    root = contentLocation cfg (hasUserHeader cfg);
  in lib.optionalAttrs (hasCfPublic cfg) {
    "${name}-cfaccess" = {
      serverName = cfg.cfAccessPublic.host;
      inherit listen;
      forceSSL = false;
      enableACME = false;
      # realip, LOG ONLY: 127.0.0.1:<port> is reachable by every local uid (rootless containers too), and any of them
      # can send CF-Connecting-IP and so choose $remote_addr — hence the backend's X-Real-IP/X-Forwarded-For too.
      # For tunnel traffic the value is the one Cloudflare's edge set. A cfAccessPublic service must never decide
      # anything on the client IP; identity comes only from the verified Access JWT.
      extraConfig = ''
        access_log /var/log/nginx/local-access.log local_noquery;
        set_real_ip_from 127.0.0.1;
        real_ip_header CF-Connecting-IP;
      '' + lib.optionalString ((cfg.maxBodySize or "") != "") ''
        client_max_body_size ${cfg.maxBodySize};
      '';
      locations = {
        "/" = root // { extraConfig = (root.extraConfig or "") + cfGate (hasUserHeader cfg); };
        # Only the token goes to the verifier: no body, no client headers (a client X-Auth-User never reaches it,
        # and the backend's Remote-User is always overwritten by contentLocation).
        "= /__cfaccess" = {
          proxyPass = "http://127.0.0.1:${toString cfVerifyPort}/verify";
          recommendedProxySettings = false;
          extraConfig = ''
            internal;
            proxy_method GET;
            proxy_pass_request_body off;
            proxy_pass_request_headers off;
            proxy_set_header Content-Length "";
            proxy_set_header Host cf-access-verify;
            proxy_set_header Cf-Access-Jwt-Assertion $http_cf_access_jwt_assertion;
            proxy_set_header X-Original-URI $cf_orig_path;
            proxy_set_header X-Original-Method $request_method;
          '';
        };
      } // lib.genAttrs (cfg.forwardAuthExempt or []) (_: let c = contentLocation cfg false; in c // {
        extraConfig = uriGuard + (cfg.forwardAuthExemptExtraConfig or "") + (c.extraConfig or "") + cfStrip;
      }) // lib.listToAttrs (map (path:
        lib.nameValuePair path { return = "403"; }
      ) (cfg.denyPaths or []))
        // lib.mapAttrs (_: p: let c = contentLocation (cfg // { port = p.port; https = false; }) (p.userHeader or false); in c // {
        proxyPass = "http://127.0.0.1:${toString p.port}${p.uri}";
        extraConfig = uriGuard + (p.extraConfig or "") + (c.extraConfig or "") + cfGate (p.userHeader or false);
      }) (cfg.proxyLocations or {});
    };
    "${name}-cfaccess-default" = {
      serverName = "_";
      inherit listen;
      default = true;
      forceSSL = false;
      enableACME = false;
      extraConfig = ''
        access_log /var/log/nginx/local-access.log local_noquery;
      '';
      locations."/".return = "444";
    };
  };

  # userHeader: pass tinyauth's Remote-User (set by gateConfigUser in the same location) to the backend.
  # Every other proxied location sends the Remote-* identity headers blank, so a client can never supply them.
  contentLocation = cfg: userHeader:
    if isStatic cfg
    then {
      root = staticRoot cfg;
      extraConfig = ''
        index index.html;
      '';
    }
    else {
      proxyPass =
        if cfg.https or false
        then "https://127.0.0.1:${toString cfg.port}"
        else "http://127.0.0.1:${toString cfg.port}";
      proxyWebsockets = true;
      # NOT recommendedProxySettings: its X-Forwarded-For is $proxy_add_x_forwarded_for, which
      # APPENDS our peer to whatever the client sent, so the header stays client-controlled. Plane's
      # auth throttle (10/min on sign-in, magic code and password reset) keys on DRF's get_ident(),
      # and with NUM_PROXIES unset DRF uses the WHOLE header as the identity — so varying it bought a
      # fresh bucket per request and the brute-force limit never fired (APLANE-28, measured
      # 2026-11-04). Every service here is reached only as tailnet client -> nginx -> backend, so the
      # socket peer IS the client: overwrite instead of append. The same six headers otherwise.
      #
      # They cannot be added next to the recommended set: nginx drops every inherited
      # proxy_set_header as soon as a location defines one, and the recommended set is `include`d
      # INSIDE this location, so a second X-Forwarded-For there would be sent twice.
      #
      # MEASURED 2026-11-04, and the whole fix rests on it: the Caddy inside plane-aio runs
      # `trusted_proxies static {$TRUSTED_PROXIES:0.0.0.0/0}` with TRUSTED_PROXIES unset, so it
      # trusts us, KEEPS the header we send and appends its own peer 172.20.0.1 (the rootless-docker
      # bridge gateway). gunicorn therefore sees "<tailnet peer>,172.20.0.1" — stable per device and
      # not client-controlled. If TRUSTED_PROXIES is ever set, or the image's Caddyfile changes, or
      # proxyPass below becomes `localhost` (::1 first, and that static list is IPv4-only), Caddy
      # REPLACES the header instead and every client collapses into ONE throttle bucket: ten failed
      # sign-ins by anybody locks out everybody, and the audit log records 172.20.0.1 for everyone.
      #
      # The nine blanked headers below (AINF-565, MEASURED 2026-11-22 on Baby Buddy v2.11.0): django-axes resolves the
      # client through python-ipware 3.0.0, whose default precedence makes a GLOBAL address in any of Client-IP,
      # X-Forwarded, X-Cluster-Client-IP, Forwarded-For, Forwarded or CF-Connecting-IP win over the private (100.64/10)
      # X-Forwarded-For we set — 7 bad logins with `Client-IP: 9.9.9.$i` gave 7 buckets and no lockout. No vhost here
      # has a proxy in front of it, so none of these is ever legitimate. X-Client-IP, True-Client-IP and Fastly-Client-IP are
      # not reachable by ipware through gunicorn (its list has them without the HTTP_ prefix): blanked for other backends
      # (chi's RealIP reads True-Client-IP). This is a deny-list: a new ipware release can add a header.
      recommendedProxySettings = false;
      extraConfig = ''
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $remote_addr;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header X-Forwarded-Host $host;
        proxy_set_header X-Forwarded-Server $hostname;
        proxy_set_header Client-IP "";
        proxy_set_header X-Client-IP "";
        proxy_set_header X-Forwarded "";
        proxy_set_header X-Cluster-Client-IP "";
        proxy_set_header Forwarded-For "";
        proxy_set_header Forwarded "";
        proxy_set_header CF-Connecting-IP "";
        proxy_set_header True-Client-IP "";
        proxy_set_header Fastly-Client-IP "";
        proxy_set_header Remote-User ${if userHeader then "$ta_remote_user" else "\"\""};
        proxy_set_header Remote-Email "";
        proxy_set_header Remote-Name "";
        proxy_set_header Remote-Groups "";
        proxy_set_header Remote-Sub "";
      '';
    };

  mkVhost = name: cfg: (mkPublicVhost name cfg) // {
    "${name}.${wildcardLocal}" = {
      listenAddresses = [ listenAddr ];
      forceSSL = true;
      useACMEHost = wildcardLocal; # Uses cert from acme.nix
      basicAuthFile = cfg.basicAuthFile or null;
      extraConfig = ''
        access_log /var/log/nginx/local-access.log local_noquery;
      '' + lib.optionalString ((cfg.maxBodySize or "") != "") ''
        client_max_body_size ${cfg.maxBodySize};
      '';
      locations = {
        "/" = rootLocation cfg;
      } // lib.optionalAttrs (hasUserHeader cfg && (cfg ? ssoLoginPath)) {
        "= ${cfg.ssoLoginPath}" = let r = rootLocation cfg; in r // {
          extraConfig = ''
            if ($args !~ "from_sso") { return 302 /?from_sso=1; }
          '' + r.extraConfig;
        };
      } // lib.optionalAttrs (isGated cfg) ({
        "= /__tinyauth" = {
          proxyPass = "http://127.0.0.1:${toString taPort}/api/auth/nginx";
          recommendedProxySettings = false;
          extraConfig = ''
            internal;
            proxy_pass_request_body off;
            proxy_set_header Content-Length "";
            proxy_set_header X-Original-URL "https://${name}.${wildcardLocal}$request_uri";
            proxy_set_header X-Original-Method $request_method;
            proxy_set_header X-Forwarded-Host "";
            proxy_set_header X-Forwarded-Uri "";
            proxy_set_header X-Forwarded-For $remote_addr;
            proxy_set_header X-Real-IP $remote_addr;
          '';
        };
      # Exempt locations: nginx picks the location from the NORMALISED $uri but proxy_pass without a URI forwards
      # the RAW request URI, so `/socket.io/../metrics?EIO=4&transport=polling` matched "= /metrics" and opened a
      # Kuma socket.io session with no Pocket ID gate (measured 2026-11-08, Opus audit AINF-516). Any raw path
      # that normalisation would change (%-escapes, dot segments, double slashes) gets 403 here.
      } // lib.genAttrs (cfg.forwardAuthExempt or []) (_: let c = contentLocation cfg false; in c // {
        extraConfig = ''
          if ($request_uri ~ "^[^?]*(%|/\.|//)") { return 403; }
        '' + (cfg.forwardAuthExemptExtraConfig or "") + (c.extraConfig or "");
      }))
        // lib.optionalAttrs (cfg.wellKnownDav or false) {
        "= /.well-known/carddav".return = "301 https://$host/remote.php/dav/";
        "= /.well-known/caldav".return = "301 https://$host/remote.php/dav/";
      } // lib.listToAttrs (map (path:
        lib.nameValuePair path { return = "403"; }
      ) (cfg.denyPaths or []))
        // lib.mapAttrs (_: p: let c = contentLocation (cfg // { port = p.port; https = false; }) (p.userHeader or false); in c // {
        proxyPass = "http://127.0.0.1:${toString p.port}${p.uri}";
        extraConfig = ''
          if ($request_uri ~ "^[^?]*(%|/\.|//)") { return 403; }
        '' + (p.extraConfig or "") + (c.extraConfig or "")
          + lib.optionalString (p.gated or false) (gateConfig + lib.optionalString (p.userHeader or false) gateConfigUser);
      }) (cfg.proxyLocations or {})
        // lib.mapAttrs' (prefix: dir: lib.nameValuePair "^~ ${prefix}" {
        alias = dir;
        extraConfig = gateConfig + ''
          autoindex off;
          # add_header here drops the http-level ones (grafana.nix appendHttpConfig): repeat them.
          add_header X-Frame-Options "SAMEORIGIN" always;
          add_header Referrer-Policy "strict-origin-when-cross-origin" always;
          add_header X-Content-Type-Options nosniff always;
          add_header Cache-Control "no-store" always;
          types { text/html html; application/vnd.android.package-archive apk; text/plain sha256; }
          default_type application/octet-stream;
        '';
      }) (cfg.gatedAliases or {})
        # "/android" (no slash) would fall to "/" and the backend answers 404 (Pixel, 2026-11-22). A bare redirect
        # serves nothing, so it may run before the gate.
        // lib.mapAttrs' (prefix: _: lib.nameValuePair "= ${lib.removeSuffix "/" prefix}" {
        return = "301 ${prefix}";
      }) (cfg.gatedAliases or {});
    };
  };

  # Merge all service vhosts into one attrset
  allVhosts = lib.foldl' (acc: name:
    acc // (mkVhost name services.${name}) // (mkCfPublicVhost name services.${name})
  ) {} (builtins.attrNames services);
  cfPublicServices = lib.filterAttrs (_: hasCfPublic) services;

  # tinyauth's own UI (login redirect target + OAuth callback), one label under the
  # wildcard on purpose: the cookie domain is APPURL minus its first label, and the
  # cookie name is derived from the APPURL host, so it never collides with the NAS
  # instance (tinyauth.local -> tinyauth-session-9eb76cd2, measured in the 5.2.0 source).
  tinyauthVhost = lib.optionalAttrs taEnable (mkVhost taName { port = taPort; });

  # Names of the ACL env vars must be [A-Z0-9_]; plane-dev -> PLANE_DEV.
  aclEnv = lib.concatMapAttrs (name: cfg:
    let id = lib.toUpper (lib.replaceStrings [ "-" ] [ "_" ] name); in {
      "APPS_${id}_CONFIG_DOMAIN" = "${name}.${wildcardLocal}";
      "APPS_${id}_OAUTH_GROUPS" = lib.concatStringsSep "," cfg.forwardAuthGroups;
    }) gatedServices;

in
lib.mkIf (systemSettings.nginxLocalEnable or false) {
  assertions = [
    { assertion = gatedServices == {} || taEnable;
      message = "nginxLocalServices: forwardAuthGroups set but nginxLocalTinyauth.enable is false"; }
    { assertion = lib.all (cfg: (cfg.basicAuthFile or null) == null) (lib.attrValues gatedServices);
      message = "nginxLocalServices: a forward-auth vhost cannot also use basicAuthFile"; }
    { assertion = lib.all (cfg: lib.all (k: lib.hasPrefix "= /" k || lib.hasPrefix "^~ /" k) (cfg.forwardAuthExempt or [])) (lib.attrValues services);
      message = "nginxLocalServices: forwardAuthExempt keys must be \"= /path\" or \"^~ /prefix/\""; }
    { assertion = lib.all (cfg: !(cfg ? ssoLoginPath) || (hasUserHeader cfg && builtins.match "/[a-z0-9/-]+/" cfg.ssoLoginPath != null)) (lib.attrValues services);
      message = "nginxLocalServices: ssoLoginPath needs forwardAuthUserHeader and must look like \"/login/\""; }
    { assertion = lib.all (cfg: !(cfg ? ssoLoginPath) || !(lib.elem "= ${cfg.ssoLoginPath}" ((cfg.denyPaths or []) ++ (cfg.forwardAuthExempt or [])))) (lib.attrValues services);
      message = "nginxLocalServices: ssoLoginPath collides with a denyPaths/forwardAuthExempt key (the later // would drop the gate)"; }
    { assertion = lib.all (cfg: lib.all (p: (!(p.gated or false) || isGated cfg) && (!(p.userHeader or false) || (p.gated or false))
        && builtins.match "/[a-z0-9/_-]*" p.uri != null) (lib.attrValues (cfg.proxyLocations or {}))) (lib.attrValues services);
      message = "nginxLocalServices: proxyLocations need a gated vhost for gated=true, gated=true for userHeader, and a plain uri"; }
    { assertion = lib.all (cfg: (cfg.gatedAliases or {}) == {} || isGated cfg) (lib.attrValues services);
      message = "nginxLocalServices: gatedAliases needs forwardAuthGroups (it would be served without the gate)"; }
    { assertion = lib.all (cfg: lib.all (k: builtins.match "/[a-z0-9-]+/" k != null && builtins.match "/var/www/[a-z0-9-]+/" cfg.gatedAliases.${k} != null) (lib.attrNames (cfg.gatedAliases or {}))) (lib.attrValues services);
      message = "nginxLocalServices: gatedAliases keys must be \"/name/\" and values \"/var/www/<dir>/\" (alias needs both trailing slashes)"; }
    { assertion = lib.all (cfg: !(cfg.forwardAuthUserHeader or false) || isGated cfg) (lib.attrValues services);
      message = "nginxLocalServices: forwardAuthUserHeader needs forwardAuthGroups (the header comes from tinyauth)"; }
    { assertion = lib.all (cfg: !(isStatic cfg) && (cfg.gatedAliases or {}) == {} && !(cfg ? ssoLoginPath)
        && !(cfg.wellKnownDav or false) && (cfg.basicAuthFile or null) == null
        && builtins.isInt (cfg.cfAccessPublic.port or null) && builtins.match "[a-z0-9.-]+" (cfg.cfAccessPublic.host or "") != null)
        (lib.attrValues cfPublicServices);
      message = "nginxLocalServices: cfAccessPublic = { host; port; } only on proxy services without gatedAliases/ssoLoginPath/wellKnownDav/basicAuthFile"; }
    { assertion = let ps = map (c: c.cfAccessPublic.port) (lib.attrValues cfPublicServices); in lib.length ps == lib.length (lib.unique ps);
      message = "nginxLocalServices: every cfAccessPublic needs its own port (one default_server per listener)"; }
    { assertion = cfPublicServices == {} || !(lib.elem cfVerifyPort (map (c: c.cfAccessPublic.port) (lib.attrValues cfPublicServices)));
      message = "nginxLocalServices: cfAccessPublic.port collides with cfAccessVerifyPort"; }
    { assertion = lib.all (c: !(lib.elem c.cfAccessPublic.port (systemSettings.firewallLoopbackNginxOnlyPorts or [ ]))) (lib.attrValues cfPublicServices);
      message = "nginxLocalServices: cfAccessPublic.port is cloudflared's origin, it cannot be in firewallLoopbackNginxOnlyPorts"; }
  ];

  systemd.tmpfiles.rules = lib.concatMap (cfg: map (dir: "d ${dir} 0755 root root -")
    (lib.attrValues (cfg.gatedAliases or {}))) (lib.attrValues services);

  # Nginx vhosts for local services — ACME cert provided by acme.nix
  services.nginx = {
    enable = true;
    recommendedProxySettings = true;
    recommendedTlsSettings = true;
    # Tailnet vhosts log $host (the shared combined log can't tell vhosts apart) and $uri, never
    # $args: query strings carry API keys (a Jellyfin ApiKey leaked into the NAS NPM log, AINF-519).
    commonHttpConfig = ''
      log_format local_noquery '$remote_addr [$time_local] $host "$request_method $uri $server_protocol" $status $body_bytes_sent $request_time "$http_user_agent"';
    '' + lib.optionalString (cfPublicServices != {}) ''
      # cf-access-verify's DENY lines: the main request's raw path without the query. $uri inside the auth subrequest
      # is the subrequest's own (/__cfaccess); $request_uri keeps the main request's.
      map $request_uri $cf_orig_path { "~^(?<cfp>[^?]*)" $cfp; default ""; }
    '';
    virtualHosts = allVhosts // tinyauthVhost // {
      # Explicit default for the tailnet listener: an unknown Host gets no vhost (and so no
      # unintended ACL) — before this, the alphabetically first vhost (aion2) answered it.
      "_local-default" = {
        listenAddresses = [ listenAddr ];
        default = true;
        rejectSSL = true;
        locations."/".return = "444";
      };
    };
  };

  services.tinyauth = lib.mkIf taEnable {
    enable = true;
    environmentFile = "/etc/secrets/tinyauth-local.env";
    settings = {
      SERVER_ADDRESS = "127.0.0.1";
      SERVER_PORT = taPort; # 3000 is leftyworkout-backend's
      APPURL = "https://${taName}.${wildcardLocal}";
      RESOURCES_ENABLED = false;
      ANALYTICS_ENABLED = false;
      AUTH_TRUSTEDPROXIES = "127.0.0.1/32";
      AUTH_SECURECOOKIE = true;
      AUTH_SESSIONEXPIRY = 604800;       # sliding 7 d
      AUTH_SESSIONMAXLIFETIME = 2592000; # hard 30 d cap: groups are only read at login
      OAUTH_AUTOREDIRECT = "pocketid";
      OAUTH_WHITELIST = ta.whitelist or "";
      OAUTH_PROVIDERS_POCKETID_NAME = "Pocket ID";
      OAUTH_PROVIDERS_POCKETID_CLIENTID = ta.clientId or "";
      OAUTH_PROVIDERS_POCKETID_AUTHURL = "https://auth.${ta.idpDomain}/authorize";
      OAUTH_PROVIDERS_POCKETID_TOKENURL = "https://auth.${ta.idpDomain}/api/oidc/token";
      OAUTH_PROVIDERS_POCKETID_USERINFOURL = "https://auth.${ta.idpDomain}/api/oidc/userinfo";
      OAUTH_PROVIDERS_POCKETID_REDIRECTURL = "https://${taName}.${wildcardLocal}/api/oauth/callback/pocketid";
      OAUTH_PROVIDERS_POCKETID_SCOPES = "openid email profile groups";
    } // aclEnv;
  };

  # Root 0400: systemd reads EnvironmentFile as PID 1, before dropping to the tinyauth user.
  homelab.secretFiles."tinyauth-local.env" = lib.mkIf taEnable {
    text = "TINYAUTH_OAUTH_PROVIDERS_POCKETID_CLIENTSECRET=${ta.clientSecret or ""}\n";
  };
}
