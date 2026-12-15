# Shared 3090 take/release for the Whisper jobs (whisper-subs subtitles and any other Whisper owner).
# Imported by each owner module: `gpu = import ./whisper-gpu/lib.nix { inherit pkgs lib config; cfg = systemSettings; }`.
#
# One lock, several owners. /run/llama-gaming/lock is the only lock llama's readers honour (preflight, reconcile, ai.py);
# each Whisper owner marks its ownership with /run/llama-gaming/lock.<owner> and release removes the lock ONLY when its
# own marker is there. With one shared marker a second owner would see "mine", stop llama under the other's container,
# find the 3090 busy, and its ExecStopPost would then remove the lock and restart llama while the other still holds the
# card (Fable audit 2026-11-28 of whisper-subs.nix:98 + 58-65). `take` runs under a flock so two owners never interleave
# between "lock free?" and "create it".
{ pkgs, lib, config, cfg }:
let
  llamaOn = cfg.llamaServerEnable or false;
  lockFile = "/run/llama-gaming/lock";
  flockFile = "/run/whisper-gpu.flock";
  docker = "${config.virtualisation.docker.package}/bin/docker";
  ctx = ../whisper-subs;                              # Dockerfile (+ whispersubs.py, unused by other owners)
  image = "whisper-subs:" + builtins.substring 0 12 (builtins.hashString "sha256" (builtins.readFile ../whisper-subs/Dockerfile));
  path = "${lib.makeBinPath [ pkgs.coreutils pkgs.util-linux pkgs.gnugrep pkgs.findutils pkgs.systemd ]}:/run/current-system/sw/bin";
in
{
  inherit lockFile image docker path;

  # Build (first run / Dockerfile change) BEFORE taking the card: llama stays up during a multi-minute pull.
  # Exit 1 = build failed (callers decide how to report it).
  ensureImage = pkgs.writeShellScript "whisper-gpu-ensure-image" ''
    export PATH=${path}
    ${docker} image inspect ${image} >/dev/null 2>&1 && exit 0
    echo "building ${image}"
    ${docker} build -q -t ${image} ${ctx} || exit 1
    # the image reaper pins whisper-subs:* (lib/docker-image-reap.nix), so drop the superseded tags here
    ${docker} images whisper-subs --format '{{.Repository}}:{{.Tag}}' | grep -vxF ${image} | xargs -r ${docker} rmi >/dev/null 2>&1 || true
    exit 0
  '';

  # take OWNER — exit 0 = the card is ours and empty; 3 = someone else holds the lock (defer); 4 = the 3090 is not empty
  # (defer; the lock IS ours, so the caller's ExecStopPost release must run, as in whisper-subs).
  take = pkgs.writeShellScript "whisper-gpu-take" ''
    export PATH=${path}
    set -u
    O=$1; L=${lockFile}
    exec 9>${flockFile}
    flock -w 30 9 || { echo "another Whisper job is taking the 3090"; exit 3; }
    if [ -e "$L" ] && [ ! -e "$L.$O" ]; then echo "3090 lock held by someone else"; exit 3; fi
    # Mark ownership first so release only ever removes our own lock; stop llama synchronously. No lock = any marker is
    # stale (llama-unlock and gamemode's customEnd remove only the lock file): clear them, or a stale lock.<O> would make
    # its owner take someone else's later lock for its own (Opus re-review 2026-11-28).
    if [ ! -e "$L" ]; then mkdir -p /run/llama-gaming; rm -f "$L".*; touch "$L.$O" "$L"; fi
    systemctl stop llama-proxy.socket llama-proxy.service llama-server.service 2>/dev/null || true
    # llama's VRAM preflight reads the amdgpu card on the NAS, not the 3090 — so require an empty 3090 ourselves.
    apps=$(nvidia-smi --query-compute-apps=pid --format=csv,noheader | wc -l)
    used=$(nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits | head -1)
    if [ "$apps" -ne 0 ] || [ "''${used:-99999}" -gt 1024 ]; then echo "3090 not empty (apps=$apps used=''${used}MiB)"; exit 4; fi
    exit 0
  '';

  # release OWNER CONTAINER — ExecStopPost: always runs (success, failure, stop, suspend). Never fails.
  release = pkgs.writeShellScript "whisper-gpu-release" ''
    export PATH=${path}
    O=$1; C=$2; L=${lockFile}
    # Container names are per owner, so removing ours is always safe — even with no marker.
    timeout 30 ${docker} rm -f "$C" >/dev/null 2>&1 || true
    # Not ours (deferred before take, rc 3, image build failed): touch nothing else. Without this, a deferral while the
    # OTHER owner's container is on the card took the "would not stop" branch below — a false alert per retry (Opus audit).
    [ -e "$L.$O" ] || exit 0
    # live-restore keeps a container running if dockerd dies, and then `inspect` fails too: also require an empty 3090
    if timeout 10 ${docker} inspect "$C" >/dev/null 2>&1 || [ "$(nvidia-smi --query-compute-apps=pid --format=csv,noheader 2>/dev/null | wc -l)" -ne 0 ]; then
      # dockerd wedged: the container may still hold the 3090 — keep the lock (llama stays off) and say so
      stamp=/run/whisper-gpu.alerted-$O
      # also the case when an unknown process holds the 3090 (take rc 4): something is on the card that we did not put there
      [ -n "$(find "$stamp" -mmin -360 2>/dev/null)" ] || { touch "$stamp"; /run/current-system/sw/bin/infra-notify send "⚠️ NAS $O: 3090 still busy after release (container would not stop, or an unknown process) — lock kept, llama stays off; check docker / nvidia-smi" >/dev/null 2>&1 || true; }
      exit 0
    fi
    if [ -e "$L.$O" ]; then
      rm -f "$L" "$L.$O"
      # llama-gaming.path (PathModified) folds a change made while its reconcile still runs into that run, so the unlock can be
      # lost and the socket stay down (reproduced, Opus audit 2026-11-12): wait for the reconcile, then run it once more ourselves.
      ${lib.optionalString llamaOn ''
      for _ in $(seq 30); do [ "$(systemctl show -P ActiveState llama-gaming.service)" = inactive ] && break; sleep 1; done
      systemctl start llama-gaming.service || true
      ''}
    fi
    exit 0
  '';
}
