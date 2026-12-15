# Whisper English subtitles on demand (NAS 3090). Plan + measurements: docs/akunito/plans/nas-whisper-subs.md.
#
# Rule (Diego 2026-11-09): the GPU is taken per batch only, then released — no resident container, no clash with llama-server.
# Rule (Diego 2026-11-12): fully automatic for videos still without English subs after 48 h, and NOTHING else may depend on it:
#   - producers (the subtitle-check container's whisperq.py, `whisper-subs-request`) only drop `<name>.req` files into <queue>/spool and move on;
#   - a timer runs it hourly 17:00-23:00 only (Diego 2026-11-12; `whisper-subs-request --now` = on demand, any hour), skips silently while the spool is empty, defers (exit 0, requests kept)
#     while the gaming lock belongs to someone else, llama is answering, or the 3090 is not empty;
#   - the container has no network (model already in modelsDir, HF offline) and writes `<video>.en.whisper.srt` atomically;
#   - Jellyfin transcodes with VAAPI on the AMD card (renderD128), so taking the 3090 never touches playback.
# A request file = one line `path<TAB>lang<TAB>audio_index` (path = the subtitle-check container's /data/... form or a host path under mediaRoot;
# lang = 2-letter Whisper code or "auto"; "en" transcribes, anything else translates). done/ and failed/ keep the names so
# producers never re-queue the same video.
{ pkgs, lib, config, systemSettings, ... }:

let
  cfg = systemSettings;
  enabled = cfg.whisperSubsEnable or false;
  queue = cfg.whisperSubsQueueDir or "";
  mediaRoot = cfg.whisperSubsMediaRoot or "";
  ctPrefix = cfg.whisperSubsContainerPrefix or "";   # producer-side path prefix (subtitle-check container: /data/)
  hostPrefix = cfg.whisperSubsHostPrefix or "";      # ... and what it means on the host
  modelsDir = cfg.whisperSubsModelsDir or "/var/lib/whisper/models";
  maxPerRun = toString (cfg.whisperSubsMaxPerRun or 8);      # ~5 min of GPU at 20-60 s per video: llama is down only that long
  recentS = cfg.whisperSubsLlamaRecentSeconds or 1800;      # defer while the loaded model answered within this many seconds
  schedule = cfg.whisperSubsSchedule or "*-*-* 17..22:20:00";
  windowStart = cfg.whisperSubsWindowStartHour or 17;          # automatic runs only inside [start, end) local hours (Diego 2026-11-12);
  windowEnd = cfg.whisperSubsWindowEndHour or 23;              # manual `whisper-subs-request --now` ignores the window
  llamaOn = cfg.llamaServerEnable or false;
  llamaPort = toString (cfg.llamaServerPort or 8090);
  # GPU lock, image and take/release are shared with the other Whisper owners (whisper-gpu/lib.nix): per-owner marker lock.whisper-subs.
  gpu = import ./whisper-gpu/lib.nix { inherit pkgs lib config; cfg = systemSettings; };
  lockFile = gpu.lockFile;                            # the only lock llama's readers honour (preflight, reconcile, ai.py)
  docker = gpu.docker;
  ctx = ./whisper-subs;                               # Dockerfile + whispersubs.py
  image = gpu.image;

  # Last state for the NAS /status endpoint (ai-presets jobs(): Waybar custom/nas-llm). Atomic, world-readable, JSON-escaped.
  statusFile = "/var/lib/whisper/status.json";
  setStatus = pkgs.writeShellScript "whisper-subs-status" ''
    # args: state reason batch done made   (queued is counted live by the reader)
    ${pkgs.python3}/bin/python3 - "$@" <<'PY'
import json,os,sys,time
f="${statusFile}";a=sys.argv[1:]+["","0","0","0"]
try: old=json.load(open(f))
except Exception: old={}
d={"state":a[0],"reason":a[1],"batch":int(a[2] or 0),"done":int(a[3] or 0),"made":int(a[4] or 0),"ts":int(time.time()),
   "last_run":old.get("last_run"),"last_made":old.get("last_made")}
if a[0] in ("idle","failed","interrupted"): d["last_run"],d["last_made"]=d["ts"],d["made"]
os.makedirs(os.path.dirname(f),exist_ok=True);t=f+".tmp";open(t,"w").write(json.dumps(d));os.chmod(t,0o644);os.replace(t,f)
PY
  '';

  release = pkgs.writeShellScript "whisper-subs-release" ''
    # ExecStopPost: always runs (success, failure, stop, suspend). The shared release removes the lock only if this unit
    # created it (marker lock.whisper-subs; lock.whisper = the pre-AINF-598 name, still ours if a batch spans the deploy).
    [ -e ${lockFile}.whisper ] && [ ! -e ${lockFile}.whisper-subs ] && mv -f ${lockFile}.whisper ${lockFile}.whisper-subs
    ${gpu.release} whisper-subs whisper-subs
    # killed mid-batch (stop, suspend, timeout): never leave "running" behind
    if grep -q '"state": "running"' ${statusFile} 2>/dev/null; then ${setStatus} interrupted "stopped mid-batch ($SERVICE_RESULT)"; fi
    exit 0
  '';

  run = pkgs.writeShellScript "whisper-subs-run" ''
    set -u
    shopt -s nullglob
    Q=${lib.escapeShellArg queue}; S=$Q/spool; ROOT=${lib.escapeShellArg mediaRoot}
    reqs=("$S"/*.req)
    [ ''${#reqs[@]} -gt 0 ] || exit 0
    [ -d "$ROOT" ] || { echo "media root $ROOT not mounted — deferring"; exit 0; }
    owner=$(stat -c %u:%g "$S")
    mkdir -p "$Q/done" "$Q/failed" "$Q/attempts" && chown "$owner" "$Q/done" "$Q/failed" "$Q/attempts"
    fail() { echo "reject $(basename "$1"): $2"; mv -f "$1" "$Q/failed/" ; }
    note() { /run/current-system/sw/bin/infra-notify send "$1" >/dev/null 2>&1 || true; }
    note_once() { stamp=/var/lib/whisper/notified-$(date +%F); [ -e "$stamp" ] || { touch "$stamp"; note "$1"; }; }

    # Build (first run / Dockerfile change) BEFORE taking the card: llama stays up during a multi-minute pull (shared helper).
    if ! ${gpu.ensureImage}; then
      note_once "⚠️ NAS whisper-subs: image build failed — requests kept, retrying hourly"
      ${setStatus} failed "image build failed"
      exit 1
    fi

    # GPU availability: defer (exit 0, requests stay) rather than fail.
    # Someone else holds the lock: the gaming VM, a DESK-side lock, or another Whisper owner (its own marker lock.<owner>).
    if [ -e ${lockFile} ] && [ ! -e ${lockFile}.whisper-subs ] && [ ! -e ${lockFile}.whisper ]; then echo "3090 lock held by someone else — deferring"; ${setStatus} deferred "gaming lock / other Whisper job"; exit 0; fi
    ${lib.optionalString llamaOn ''
    # Busy = a request in flight OR the loaded model answered within ${toString recentS} s (Diego 2026-11-12: never cut a reasoner
    # session between two turns — stopping llama refuses the next prompt until this batch ends). Only asked while the
    # proxy is up: a GET on a cold socket would load the 21 GB model.
    # idle_s has no entry for the loaded model right after a gate restart (last_used is filled when a request ends): then the
    # proxy's own uptime stands in, so a deploy that restarts llama-proxy mid-session still counts as recent use.
    if systemctl is-active -q llama-proxy.service; then
      up=$(( $(date +%s) - $(systemctl show -P ActiveEnterTimestamp llama-proxy.service | xargs -I{} date -d {} +%s 2>/dev/null || echo 0) ))
      why=$(curl -s -m 3 http://127.0.0.1:${llamaPort}/gate/status | UP="$up" python3 -c 'import json,os,sys
try:
    d=json.load(sys.stdin); n=sum(d.get("inflight",{}).values()); m=d.get("loaded"); idle=(d.get("idle_s") or {}).get(m) if m else None
    if idle is None and m: idle=int(os.environ.get("UP","0"))
    if n: print(f"{n} request(s) in flight")
    elif m and idle < ${toString recentS}: print(f"{m} used {int(idle)} s ago")
except Exception: print("gate status unreadable")' 2>/dev/null || echo "gate status unreadable")
      if [ -n "$why" ]; then echo "llama busy ($why) — deferring"; ${setStatus} deferred "llama: $why"; exit 0; fi
    fi
    ''}

    # Validate requests (argv only, never a shell): path under mediaRoot, regular file; lang 2 letters or auto.
    list=/run/whisper-subs/list.tsv; : > "$list"; taken=(); outs=()
    for r in "''${reqs[@]}"; do
      [ ''${#taken[@]} -ge ${maxPerRun} ] && break
      # the spool is writable by the subtitle-check container: only regular, non-symlink files; never echo their content
      if [ -L "$r" ] || [ ! -f "$r" ]; then fail "$r" "not a regular file"; continue; fi
      IFS=$'\t' read -r p lang ai < <(head -c 4096 -- "$r") || true
      [[ "''${lang:-}" =~ ^(auto|[a-z]{2})$ ]] || { fail "$r" "bad lang"; continue; }
      [[ "''${ai:-}" =~ ^[0-9]{1,2}$ ]] || ai=-
      ${lib.optionalString (ctPrefix != "") ''case "$p" in ${lib.escapeShellArg ctPrefix}*) p=${lib.escapeShellArg hostPrefix}"''${p#${lib.escapeShellArg ctPrefix}}";; esac''}
      rp=$(realpath -e -- "$p" 2>/dev/null) || { fail "$r" "video missing"; continue; }
      case "$rp" in "$ROOT"/*) ;; *) fail "$r" "outside media root"; continue;; esac
      [ -f "$rp" ] || { fail "$r" "not a file"; continue; }
      printf '%s\t%s\t%s\n' "$lang" "$ai" "$rp" >> "$list"; taken+=("$r"); outs+=("''${rp%.*}.en.whisper.srt")
    done
    [ ''${#taken[@]} -gt 0 ] || exit 0

    # Take the card through the shared helper (flock + marker lock.whisper-subs + llama stopped + empty-3090 check).
    # rc 3 = another owner got there first (nothing touched); rc 4 = the 3090 is not empty (the lock is ours: release frees it).
    [ -e ${lockFile}.whisper ] && [ ! -e ${lockFile}.whisper-subs ] && mv -f ${lockFile}.whisper ${lockFile}.whisper-subs
    why=$(${gpu.take} whisper-subs); trc=$?
    if [ "$trc" -ne 0 ]; then echo "$why — deferring"; ${setStatus} deferred "''${why:0:60}"; exit 0; fi

    n=''${#taken[@]}; k=0; prog=/run/whisper-subs/done.count; echo 0 > "$prog"; ${setStatus} running "" "$n" 0
    # one JSON line per finished video -> progress for the widget
    ${docker} run --rm --init --name whisper-subs --log-driver none --network none \
      --device nvidia.com/gpu=all --memory 12g --user "$(stat -c %u:%g "$ROOT")" -e HOME=/tmp \
      -v "$ROOT:$ROOT" -v ${modelsDir}:/models:ro -v ${ctx}/whispersubs.py:/whispersubs.py:ro -v "$list:/list.tsv:ro" \
      ${image} python /whispersubs.py --novad --list /list.tsv | while IFS= read -r l; do
        echo "$l"; case "$l" in '{"video"'*) k=$((k+1)); echo "$k" > "$prog"; ${setStatus} running "" "$n" "$k";; esac
      done
    rc=''${PIPESTATUS[0]}; k=$(cat "$prog" 2>/dev/null || echo 0)   # results finished before rc (the loop ran in a subshell)

    made=0; names=()
    for i in "''${!taken[@]}"; do
      if [ -s "''${outs[$i]}" ]; then mv -f "''${taken[$i]}" "$Q/done/"; made=$((made+1)); names+=("$(basename "''${outs[$i]%.en.whisper.srt}")")
      elif [ "$rc" -eq 0 ]; then fail "''${taken[$i]}" "no output (0 cues or error, see journal)"
      elif [ "$i" -eq "$k" ] && { [ "$rc" -lt 125 ] || [ "$rc" -gt 127 ]; }; then
        # rc != 0 mid-batch (OOM, CUDA abort): only the video being processed (index k) takes a strike; 3 strikes -> failed/.
        # 125-127 = docker/CDI could not start at all: nobody's fault, no strike (Opus re-audit 2026-11-12). Others just wait.
        a="$Q/attempts/$(basename "''${taken[$i]}")"; c=$(( $(cat "$a" 2>/dev/null || echo 0) + 1 )); echo "$c" > "$a"
        if [ "$c" -ge 3 ]; then fail "''${taken[$i]}" "3 crashed runs"; rm -f "$a"; fi
      fi
    done
    echo "whisper-subs: $made generated, rc=$rc"
    if [ "$rc" -eq 0 ]; then ${setStatus} idle "" "$n" "$n" "$made"; else ${setStatus} failed "run failed rc=$rc" "$n" 0 "$made"; fi
    if [ "$made" -gt 0 ]; then
      more=""; [ "$made" -gt 1 ] && more=" (+$((made-1)) more)"
      note "🎬 NAS whisper-subs: $made English subtitle(s) generated — ''${names[0]:0:60}$more"
    fi
    if [ "$rc" -ne 0 ]; then note_once "⚠️ NAS whisper-subs: run failed (rc=$rc) — requests kept, retrying hourly"; exit "$rc"; fi
  '';

  request = pkgs.writeShellScriptBin "whisper-subs-request" ''
    # Manual: whisper-subs-request [--lang xx|auto] [--now] video...  (run with sudo; default lang auto)
    set -eu
    lang=auto; now=0
    while [ $# -gt 0 ]; do case "$1" in --lang) lang=$2; shift 2;; --now) now=1; shift;; *) break;; esac; done
    S=${lib.escapeShellArg queue}/spool; [ -d "$S" ] || { echo "no spool dir $S" >&2; exit 1; }
    for v in "$@"; do
      rp=$(realpath -e -- "$v")
      key=$rp; ${lib.optionalString (ctPrefix != "") ''case "$rp" in ${lib.escapeShellArg hostPrefix}*) key=${lib.escapeShellArg ctPrefix}"''${rp#${lib.escapeShellArg hostPrefix}}";; esac''}
      n=0000000000-$(printf '%s' "$key" | md5sum | cut -c1-32).req   # same md5 as whisperq (producer path form); 0… sorts first
      printf '%s\t%s\t-\n' "$rp" "$lang" > "$S/.$n.tmp" && chown "$(stat -c %u:%g "$S")" "$S/.$n.tmp" && mv "$S/.$n.tmp" "$S/$n"
      echo "queued $rp ($lang)"
    done
    [ "$now" = 1 ] && systemctl start --no-block whisper-subs.service
    exit 0
  '';
in
{
  config = lib.mkIf enabled {
    assertions = [
      { assertion = queue != "" && mediaRoot != "";
        message = "whisperSubsEnable needs whisperSubsQueueDir and whisperSubsMediaRoot"; }
      { assertion = cfg.nvidiaContainerToolkitEnable or false;
        message = "whisperSubsEnable needs nvidiaContainerToolkitEnable (CDI --device nvidia.com/gpu=all)"; }
    ];

    environment.systemPackages = [ request ];

    systemd.services.whisper-subs = {
      description = "Whisper English subtitles for queued videos (3090, on demand)";
      after = [ "docker.service" ];
      requires = [ "docker.service" ];
      conflicts = [ "sleep.target" ];
      before = [ "sleep.target" ];
      # No tmpfiles for the queue: it lives on a ZFS dataset that may not be mounted yet at boot; the producer creates spool/.
      unitConfig.ConditionDirectoryNotEmpty = "${queue}/spool";
      path = [ pkgs.coreutils pkgs.findutils pkgs.gnugrep pkgs.curl pkgs.python3 pkgs.systemd "/run/current-system/sw" ];
      serviceConfig = {
        Type = "oneshot";
        RuntimeDirectory = "whisper-subs";
        StateDirectory = "whisper";
        ExecStart = run;
        ExecStopPost = release;
        TimeoutStartSec = "2h";   # first run may build the image (~6 GB pull); videos measured 7-60 s each (Collapse/Kingdom 2026-11-12)
        Nice = 10;
        IOSchedulingClass = "idle";
      };
    };
    # The timer starts a gate, not the worker: the hour is re-checked so a moved clock or an odd OnCalendar never runs it early.
    systemd.services.whisper-subs-scheduled = {
      description = "Start whisper-subs if inside the automatic window";
      serviceConfig.Type = "oneshot";
      script = ''
        h=$(${pkgs.coreutils}/bin/date +%-H)
        if [ "$h" -ge ${toString windowStart} ] && [ "$h" -lt ${toString windowEnd} ]; then
          ${pkgs.systemd}/bin/systemctl start --no-block whisper-subs.service
        else echo "outside ${toString windowStart}:00-${toString windowEnd}:00 — not starting"; fi
      '';
    };
    systemd.timers.whisper-subs-scheduled = {
      description = "Run queued Whisper subtitle requests in the evening window";
      wantedBy = [ "timers.target" ];
      timerConfig = { OnCalendar = schedule; Persistent = false; };
    };
  };
}
