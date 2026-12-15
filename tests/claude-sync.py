import shlex, time, uuid

HUB = "/home/alice/claude-sync"
KEY = "-p"  # project directories are named after their path: /p


def sh(m, cmd, check=True):
    # A login shell of alice, with the runtime directory that pam would give.
    line = "cd /p && export XDG_RUNTIME_DIR=/run/user/1000 && " + cmd
    run = f"su - alice -c {shlex.quote(line)} </dev/null"
    return m.succeed(run) if check else m.execute(run)[1]


def tmux(m, cmd):
    return sh(m, "tmux -S /run/user/1000/lab " + cmd)


def server(m):
    "A tmux server of the user's manager, as on the real machines: its panes get scopes of their own, and end when the manager does."
    sh(m, "systemd-run --user --quiet --unit=lab-tmux --property=KillMode=mixed --property=Type=forking "
          "tmux -S /run/user/1000/lab -f /dev/null new-session -d -s main -c /p")


def lease(u):
    return hub.execute(f"cut -d' ' -f1,3 {HUB}/leases/{u}")[1].strip()


def wait_lease(u, want, secs=30):
    t = time.monotonic()
    while lease(u) != want:
        assert time.monotonic() - t < secs, f"lease of {u}: {lease(u)!r}, wanted {want!r}"
        time.sleep(0.3)


def md5(m, u):
    path = f"{HUB}/sessions/projects/{KEY}/{u}.jsonl" if m is hub else f"/home/alice/.claude/projects/{KEY}/{u}.jsonl"
    return m.succeed(f"md5sum < {path}")


def opened(m, n):
    m.wait_until_succeeds(f"[ $(wc -l < /home/alice/opened) -ge {n} ]", timeout=90)


def started(m):
    return sh(m, "tail -n 1 ~/started").strip()


def quiet(m):
    "Until nothing of claude-sync runs there any more: what a session leaves behind goes on after it released its lease."
    m.wait_until_fails("pgrep -f '/bin/[c]laude-sync [bsr]'", timeout=120)


def claude(m, args, *lines, env=""):
    "One session from start to end: the lines are its turns."
    feed = "; ".join(f"echo {shlex.quote(x)}; sleep 1" for x in lines)
    return sh(m, f"({feed}; sleep 0.5) | {env} claude {args} 2>&1")


start_all()
for m in (a, b, hub):
    m.wait_for_unit("multi-user.target")
for m in (a, b):
    m.succeed("install -d -o alice /p; install -d -o alice -g users -m 700 /home/alice/.claude")
    m.wait_for_unit("user@1000.service")
sh(a, "chmod 700 ~ ~/.config; claude-sync init")
sh(b, "claude-sync init; claude-sync sync")

with subtest("a session closed on one machine goes on on the other: same id, no fork"):
    u = str(uuid.uuid4())
    claude(a, "", "one", "two", env=f"CLAUDE_ID={u}")
    wait_lease(u, "A released")
    assert md5(a, u) == md5(hub, u)
    claude(b, f"--resume {u}", "three")
    assert "--fork-session" not in started(b)
    wait_lease(u, "B released")
    assert md5(b, u) == md5(hub, u)
    claude(a, f"--resume {u}", "four")
    wait_lease(u, "A released")
    turns = hub.succeed(f"cat {HUB}/sessions/projects/{KEY}/{u}.jsonl")
    assert [w in turns for w in ("a one", "a two", "b three", "a four")] == [True] * 4 and turns.count("turn") == 4, turns + a.succeed("cat /home/alice/.local/state/claude-sync/log") + b.succeed("cat /home/alice/.local/state/claude-sync/log /home/alice/context /home/alice/.claude/projects/-p/*.jsonl")

with subtest("open on one machine: the other forks it"):
    server(a)
    tmux(a, f"new-window -c /p 'claude --resume {u}'")
    wait_lease(u, "A held")
    claude(b, f"--resume {u}", "five")
    assert "--fork-session" in started(b), started(b)
    hub.fail(f"grep -q five {HUB}/sessions/projects/{KEY}/{u}.jsonl")
    tmux(a, "kill-window")
    wait_lease(u, "A released")


def forks(m):
    return int(sh(m, "grep -c ' fork ' ~/.local/state/claude-sync/events 2>/dev/null || true").strip() or 0)


with subtest("no network: the session starts here all the same, and nothing written on either side is lost"):
    before = forks(b)
    quiet(b)
    hub.block()
    b.block()
    t = time.monotonic()
    claude(b, f"--resume {u}", "written offline")
    print(sh(b, "tail -n 12 ~/.local/state/claude-sync/log"))
    print(f"offline start and end: {time.monotonic() - t:.0f}s")
    assert "--fork-session" not in started(b) and forks(b) == before
    hub.unblock()
    b.unblock()
    hub.wait_until_succeeds("ping -c1 b")
    quiet(b)
    sh(b, "claude-sync renew; claude-sync sync")
    # b did not have a's last turn: what it wrote is a session of its own, and a's is as a left it
    hub.succeed(f"grep -rq 'written offline' {HUB}/sessions")
    hub.succeed(f"grep -q four {HUB}/sessions/projects/{KEY}/{u}.jsonl")
    hub.fail(f"grep -q 'written offline' {HUB}/sessions/projects/{KEY}/{u}.jsonl")

with subtest("boot restore: every pane gets its claude, with the hub there, gone and slow"):
    a.succeed("modprobe sch_netem || true")
    for name in ("there", "gone", "slow"):
        us = [str(uuid.uuid4()) for _ in range(10)]
        for x in us:
            claude(a, "", f"before {x}", env=f"CLAUDE_ID={x}")
        for x in us:
            wait_lease(x, "A released")
        sh(a, "rm -f ~/opened ~/started; echo 0 > ~/.local/state/claude-sync/last-ok; rm -f ~/.local/state/claude-sync/last-fail")
        sh(a, "tmux -S /run/user/1000/lab kill-server || true; systemctl --user reset-failed || true", check=False)
        server(a)
        rows = ""
        for i, x in enumerate(us):
            tmux(a, f"new-window -t main:{i + 11} -c /p")
            rows += f"main\\t{i + 11}\\t0\\t/p\\t{x}\\thook\\t\\n"
        sh(a, f"mkdir -p ~/.tmux/resurrect; printf '{rows}' > ~/.tmux/resurrect/{name}.txt.claude; touch ~/.tmux/resurrect/{name}.txt; ln -sfn {name}.txt ~/.tmux/resurrect/last")
        quiet(a)
        if name == "gone":
            hub.block(); a.block()
        if name == "slow":
            hub.succeed("tc qdisc add dev eth1 root netem delay 1s")
        t = time.monotonic()
        tmux(a, "run-shell -b /etc/restore-worker")
        opened(a, 10)
        print(f"RESTORE, hub {name}: 10 panes in {time.monotonic() - t:.0f}s")
        assert time.monotonic() - t < 60
        assert sorted(sh(a, "cat ~/opened").split()) == sorted(us), "not the same sessions"
        a.fail("grep -q fork-session /home/alice/started")
        if name == "gone":
            hub.unblock(); a.unblock(); hub.wait_until_succeeds("ping -c1 a")
        if name == "slow":
            hub.succeed("tc qdisc del dev eth1 root")
        tmux(a, "kill-server")
        quiet(a)
        sh(a, "claude-sync renew", check=False)
        for x in us:
            wait_lease(x, "A released", 60)
    server(a)

with subtest("shutdown with 13 sessions open: every lease is released and every turn is on the hub"):
    us = [str(uuid.uuid4()) for _ in range(13)]
    for i, x in enumerate(us):
        tmux(a, f"new-window -c /p -n w{i} 'CLAUDE_ID={x} claude'")
    for x in us:
        wait_lease(x, "A held", 90)
    for i in range(13):
        tmux(a, f"send-keys -t w{i} 'last words {i}' Enter")
    a.wait_until_succeeds("[ $(grep -rl 'last words' /home/alice/.claude/projects | wc -l) = 13 ]")
    t = time.monotonic()
    a.shutdown()
    print(f"shutdown took {time.monotonic() - t:.0f}s")
    left = [x for x in us if lease(x) != "A released"]
    missing = [x for i, x in enumerate(us) if hub.execute(f"grep -q 'last words {i}' {HUB}/sessions/projects/{KEY}/{x}.jsonl")[0] != 0]
    print(a.name, "log:", "" if not (left or missing) else [a.start(), a.wait_for_unit("multi-user.target"), a.succeed("tail -n 40 /home/alice/.local/state/claude-sync/log")][2])
    print(f"LEFT HELD: {len(left)} of 13; LAST TURN MISSING: {len(missing)} of 13")
    assert not left and not missing

with subtest("after the shutdown the other machine goes on with them, without a fork"):
    claude(b, f"--resume {us[0]}", "from b")
    assert "--fork-session" not in started(b)
    hub.succeed(f"grep -q 'from b' {HUB}/sessions/projects/{KEY}/{us[0]}.jsonl")
