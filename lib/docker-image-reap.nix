# docker-image-reap — the weekly image/cache reaper behind the root `docker-image-prune`
# unit (system/app/docker.nix) and the rootless `docker-prune` user unit
# (system/app/docker-rootless-maintenance.nix). Talks to whatever daemon DOCKER_HOST names.
#
# `docker image prune` only removes DANGLING images. Old tagged images that no container
# uses were never removed: VPS_PROD had 76 images / 48 GB, 30.6 GB of it reclaimable, on
# 2026-10-15 (AINF-425). This also removes those, with a protect list, because
# `image prune -a --filter until=` has no name exclusion and dates by build time, not arrival.
#
# Removed: images no container references (stopped ones count), whose newest of Created /
# LastTagTime (= when it arrived here) is older than --days, and none of whose tags is
# protected. Then dangling images, then build cache unused for --cache-days (0 = no age
# filter), then --cache-max (`--max-used-space`). With --anon-volume-days: dangling volumes
# with a 64-hex name and no com.docker.compose.project label, created more than N days ago
# (a stopped container keeps its volumes non-dangling; dockerd refuses rm of one in use).
# VPS_PROD 2026-10-22 (AINF-474), Docker 29.8.2 / BuildKit 0.33.1, measured:
# `builder prune --filter until=168h` freed 0.97 GB of a 21.16 GB cache and left entries
# last used 4-6 weeks ago; plain `builder prune -f` then freed 12.26 GB (7.93 GB left, all
# non-dangling layer cache). The weekly run had reported "42GB -> 42GB, freed 10MB".
# None of the 95 anonymous volumes there carried com.docker.volume.anonymous, hence the name test.
# Protected:
#   plane-aku/*                   2 newest per repo + every ~/.homelab/*/.previous-image (the
#                                 image plane-deploy --rollback swaps back to — no container
#                                 references it, so without this it would go after 30 days)
#   mcr.microsoft.com/dotnet/sdk  scripts/rbuild; a new pull must not happen inside a routine
#                                 build (CLAUDE.md, VPS disk)
#   rea-sandbox:*                 REA manages these itself (ensure_image); Nix-built, so
#                                 Created is 1970 and every one would look ancient
#   itzg/minecraft-server:*       NAS AkuCraft stacks sit down with no container between the
#                                 bot's /start (compose up); a missing :latest would be
#                                 re-pulled newer, changing the Java under a modded server
#   leftyworkout-backend:latest   LiftCraft LW-162: after the production cutover LIVE runs the
#   leftyworkout-frontend:latest  :live images and these become the test-stack rollback for the
#                                 30-day soak; unused, they would go exactly when the soak ends
#   localhost/babybuddy-aku:*     Baby Buddy releases (AINF-578): built locally, cannot be pulled back, each one is a rollback
#   localhost/babybuddy-stock:*   target of scripts/babybuddy/deploy.sh; ~30 MB of own layer each on the shared stock base.
#                                 Build tags (localhost/babybuddy-aku-build:*) are not protected and go after 30 days
#   nas-ondemand/*                `nas-svc` tags calibre, romm and unifi images; those stacks also
#                                 sit down with no container, and the tag is also what stops
#                                 calibre's digest-only image from counting as dangling
#
# Age note: a pulled image has LastTagTime zero, so an unreferenced one is dated by its build,
# not its arrival, and can go at the first run after `compose down` (romm at "94d", 2026-11-01).
#
# Removal is `docker image rm REF` without -f: dockerd refuses an image a container still
# uses, a second net under the in-use check (containers can appear between the two).
{ pkgs, docker, cacheDays ? 7, cacheMax ? null, anonVolumeDays ? null }:

pkgs.writeShellApplication {
  name = "docker-image-reap";
  runtimeInputs = [ docker pkgs.coreutils pkgs.gawk pkgs.gnused ];
  text = ''
    days=30 cache_days=${toString cacheDays} cache_max="${if cacheMax == null then "" else cacheMax}"
    vol_days="${if anonVolumeDays == null then "" else toString anonVolumeDays}" dry=false
    while [ $# -gt 0 ]; do
      case $1 in
        -n|--dry-run) dry=true ;;
        --days) days=$2; shift ;;
        --cache-days) cache_days=$2; shift ;;
        --cache-max) cache_max=$2; shift ;;
        --anon-volume-days) vol_days=$2; shift ;;
        *) echo "usage: docker-image-reap [--dry-run] [--days N] [--cache-days N] [--cache-max SIZE] [--anon-volume-days N]" >&2; exit 2 ;;
      esac
      shift
    done

    # docker system df prints decimal units ("40.52GB", "94.21kB", "0B")
    df_bytes() {
      docker system df --format '{{.Type}}|{{.Size}}' \
        | awk -F'|' -v t="$1" '$1 == t { sub(/B$/, "", $2); print toupper($2) }' \
        | numfmt --from=si
    }
    used() { echo $(( $(df_bytes Images) + $(df_bytes "Build Cache") )); }
    human() { numfmt --to=si --suffix=B "$1"; }

    before=$(used)
    now=$(date +%s)
    cutoff=$(( now - days * 86400 ))

    declare -A in_use=() keep=() created=() size=() refs=()

    # A container removed between `ps` and `inspect` fails the inspect; retry on a fresh list.
    for _ in 1 2 3; do
      mapfile -t cids < <(docker ps -aq)
      [ ''${#cids[@]} -eq 0 ] && break
      if ids=$(docker container inspect -f '{{.Image}}' "''${cids[@]}" 2>/dev/null); then
        while read -r id; do in_use[$id]=1; done <<<"$ids"
        break
      fi
    done

    for f in "''${HOME:-/root}"/.homelab/*/.previous-image; do
      [ -f "$f" ] || continue
      read -r ref _ <"$f" && [ -n "$ref" ] && keep[$ref]="rollback ($f)"
    done

    mapfile -t lines < <(docker image ls --no-trunc --format '{{.ID}}|{{.Repository}}|{{.Tag}}')
    for l in "''${lines[@]}"; do
      IFS='|' read -r id repo tag <<<"$l"
      [ "$repo" = "<none>" ] || [ "$tag" = "<none>" ] && continue
      refs[$id]+="$repo:$tag "
    done

    if [ ''${#refs[@]} -gt 0 ]; then
      # The CLI hands the template LastTagTime untyped (no .Unix); it prints as
      # "2026-10-14 21:41:44.93 +0000 UTC", or 0001-01-01 when never tagged. date -d takes it
      # once the trailing zone name is cut.
      while IFS='|' read -r id c lt sz; do
        [ -n "$id" ] || continue
        c=$(date -d "$c" +%s)
        lt=$(date -d "''${lt% UTC}" +%s 2>/dev/null || echo 0)
        [ "$lt" -gt "$c" ] && c=$lt
        created[$id]=$c size[$id]=$sz
      done < <(docker image inspect -f '{{.Id}}|{{.Created}}|{{.Metadata.LastTagTime}}|{{.Size}}' "''${!refs[@]}")
    fi

    plane=()
    for id in "''${!refs[@]}"; do
      for ref in ''${refs[$id]}; do
        case $ref in
          plane-aku/*) plane+=("''${ref%:*} ''${created[$id]} $ref") ;;
          localhost/babybuddy-aku:*|localhost/babybuddy-stock:*|mcr.microsoft.com/dotnet/sdk:*|rea-sandbox:*|itzg/minecraft-server:*|nas-ondemand/*|ghcr.io/ggml-org/llama.cpp:*|whisper-subs:*|leftyworkout-backend:latest|leftyworkout-frontend:latest) keep[$ref]=pinned ;;  # llama.cpp: 4.35 GB, no container while llama-server is idle (AINF-453); whisper-subs: ~6 GB on-demand image, its runner removes stale tags itself
        esac
      done
    done
    if [ ''${#plane[@]} -gt 0 ]; then
      while read -r ref; do keep[$ref]="2 newest of its repo"; done < <(
        printf '%s\n' "''${plane[@]}" | sort -k1,1 -k2,2nr | awk 'n[$1]++ < 2 { print $3 }')
    fi

    removed=0 failed=0 listed=0
    for id in "''${!refs[@]}"; do
      [ -n "''${in_use[$id]:-}" ] && continue
      [ "''${created[$id]}" -lt "$cutoff" ] || continue
      skip=""
      for ref in ''${refs[$id]}; do [ -n "''${keep[$ref]:-}" ] && skip="$ref: ''${keep[$ref]}"; done
      if [ -n "$skip" ]; then echo "keep    $skip"; continue; fi
      age=$(( (now - ''${created[$id]}) / 86400 ))
      for ref in ''${refs[$id]}; do
        if $dry; then
          echo "would remove  $ref  $(human "''${size[$id]}")  ''${age}d"
        elif docker image rm "$ref" >/dev/null; then
          echo "removed  $ref  $(human "''${size[$id]}")  ''${age}d"
          removed=$((removed + 1))
        else
          failed=$((failed + 1))
        fi
      done
      listed=$((listed + ''${size[$id]}))
    done

    vols=() vremoved=0
    if [ -n "$vol_days" ]; then
      vcut=$(( now - vol_days * 86400 ))
      mapfile -t dv < <(docker volume ls -qf dangling=true)
      if [ ''${#dv[@]} -gt 0 ]; then
        while IFS='|' read -r name proj vc; do
          [[ $name =~ ^[0-9a-f]{64}$ ]] || continue
          [ -z "$proj" ] || [ "$proj" = "<no value>" ] || continue
          [ "$(date -d "$vc" +%s)" -lt "$vcut" ] && vols+=("$name")
        done < <(docker volume inspect -f '{{.Name}}|{{index .Labels "com.docker.compose.project"}}|{{.CreatedAt}}' "''${dv[@]}")
      fi
    fi

    if $dry; then
      [ ''${#vols[@]} -gt 0 ] && printf 'would remove volume  %s\n' "''${vols[@]}"
      echo "dry run: $(human "$listed") of tagged images older than ''${days}d and ''${#vols[@]} anonymous volumes would go;" \
        "dangling images and build cache (''${cache_days}d filter, cap ''${cache_max:-none}) are pruned too on a real run"
      exit 0
    fi

    docker image prune -f >/dev/null
    if [ "$cache_days" -gt 0 ]; then
      docker builder prune -f --filter "until=$((cache_days * 24))h" >/dev/null
    else
      docker builder prune -f >/dev/null
    fi
    [ -n "$cache_max" ] && docker builder prune -f --max-used-space "$cache_max" >/dev/null
    for v in "''${vols[@]}"; do docker volume rm "$v" >/dev/null && vremoved=$((vremoved + 1)); done
    after=$(used)
    echo "freed $(human $(( before > after ? before - after : 0 ))): $removed tagged refs removed, $failed refused, $vremoved anonymous volumes;" \
      "images+build cache $(human "$before") -> $(human "$after")"
    [ "$failed" -eq 0 ]
  '';
}
