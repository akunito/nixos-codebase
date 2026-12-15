#!/usr/bin/env python3
# lock-phase.py — this node's ring phase for a flake.lock (AINF-637, docs/akunito/plans/lock-rollout.md §3.1/§3.3).
# Shared by scripts/autoSystemDeploy.sh and install.sh; callers invoke it only for a deploy that changed the lock.
#   lock-phase.py STATE_FILE TEXTFILE_DIR PROFILE LOCK PHASE REV [PRE_FAILED_SYSTEM] [PRE_FAILED_USER] [PRE_UP]
# PRE_UP = post-deploy-check's pre-switch probe (autoSystemDeploy only): the second pass judges with it, so a service or
# stack already down before the deploy is a warn there too, as in the deploy's own suite.
# Forward-only per lock: blocked < deployed < suspect < confirmed < failed. A failed lock stays failed; blocked is lifted
# by a later activated deploy of the same lock; suspect (second pass red, plan §3.4) heals to confirmed, never back.
# The second-pass phases (suspect, confirmed) are written only over a record for the same lock and keep its rev,
# deploy_ts and pre-switch sets: the recheck counts only units that failed after deploy_ts. Own textfile (autodeploy_lock.prom): autoSystemDeploy's metrics() rewrites
# autodeploy.prom on every run and would drop the series. Prints one line for the caller's log.
import json, os, sys, time

RANK = {"blocked": 1, "deployed": 2, "suspect": 3, "confirmed": 4, "failed": 5}


def save(path, text):
    # a unique tmp in the same dir (two writers never share one), 0644: install.sh reads lock-status.json as the user and
    # node-exporter reads the textfile
    import tempfile
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path) or ".", prefix=".%s." % os.path.basename(path))
    os.fchmod(fd, 0o644)
    with os.fdopen(fd, "w") as o:
        o.write(text); o.flush(); os.fsync(o.fileno())
    os.replace(tmp, path)


def main(a):
    f, d, prof, lock, ph, rev = a[:6]
    pfs = a[6] if len(a) > 6 else ""
    pfu = a[7] if len(a) > 7 else ""
    pup = a[8].split() if len(a) > 8 else None
    if ph not in RANK:
        print("lock phase %s unknown — nothing written" % ph); return 2
    try:
        old = json.load(open(f))
    except Exception:
        old = {}
    if ph in ("suspect", "confirmed") and old.get("lock_sha") != lock:
        # a second pass judges the lock that was deployed: a record for another lock (a deploy overlapped the pass) wins
        print("lock phase %s for %s refused: the record is for lock %s" % (ph, lock[:8], (old.get("lock_sha") or "none")[:8])); return 0
    if old.get("lock_sha") == lock and RANK.get(old.get("phase"), 0) >= RANK[ph]:
        cur = old; msg = "lock phase stays %s for %s (forward-only, not %s)" % (old.get("phase"), lock[:8], ph)
    else:
        now = int(time.time())
        cur = {"lock_sha": lock, "phase": ph, "ts": now, "rev": rev, "deploy_ts": now,
               "pre_failed_system": pfs.split(), "pre_failed_user": pfu.split()}
        if pup is not None: cur["pre_up"] = pup
        if ph in ("suspect", "confirmed"):
            for k in ("rev", "pre_failed_system", "pre_failed_user", "pre_up"):
                if k in old: cur[k] = old[k]
            cur["deploy_ts"] = old.get("deploy_ts") or old.get("ts") or now
        save(f, json.dumps(cur) + "\n"); msg = "lock phase %s for %s" % (ph, lock[:8])
    if os.path.isdir(d):
        save(os.path.join(d, "autodeploy_lock.prom"),
             "# HELP nixos_autodeploy_lock_phase Unix time this node reached the phase for the flake.lock (only deploys that changed it)\n"
             "# TYPE nixos_autodeploy_lock_phase gauge\n"
             'nixos_autodeploy_lock_phase{profile="%s",lock="%s",phase="%s"} %d\n' % (prof, cur["lock_sha"], cur["phase"], cur["ts"]))
    print(msg); return 0


if __name__ == "__main__":
    if len(sys.argv) < 7:
        print(__doc__ or "usage: lock-phase.py STATE_FILE TEXTFILE_DIR PROFILE LOCK PHASE REV [SYS] [USER]"); sys.exit(2)
    sys.exit(main(sys.argv[1:]))
