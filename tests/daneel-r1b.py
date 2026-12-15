# See daneel-r1b.nix. Every command runs as alice: the tmux servers are hers.
import json


def q(s):
    return "'" + s.replace("'", "'\\''") + "'"


def on(m, cmd):
    return m.succeed(f"su - alice -c {q(cmd)}")


def remote_tabs(fmt):
    return f"su - alice -c {q(f'tmux list-windows -t main -f {q(chr(35) + "{@daneel_host}")} -F {q(fmt)}')}"


def open_b():
    # as the panel's popup runs it: TMUX names this server, DANEEL_CLIENT the client in front
    env = "TMUX=$(tmux display -p '#{socket_path},#{pid},0') DANEEL_CLIENT=$(tmux list-clients -F '#{client_name}' | head -1)"
    rc, out = a.execute(f"su - alice -c {q(env + ' ' + daneel + ' open ' + target + ' 2>&1')}")
    print(out)
    assert rc == 0, f"daneel open ended with {rc}"


def tab(fmt):
    return a.succeed(remote_tabs(fmt)).strip()


start_all()
for m in (a, b):
    m.wait_for_unit("multi-user.target")
    m.wait_for_unit("sshd.service")
# the Daneel the flag installs (home-manager puts it in PATH; here it is the one the tmux.conf calls)
daneel: str = a.succeed("grep -o '/nix/store/[^ ]*/bin/daneel' /etc/daneel-test/tmux.conf | head -1").strip()
assert daneel, "no daneel in the tmux.conf"
target: str = ""

with subtest("b: an agent that asks, in a pane whose program is called claude"):
    on(b, "cp $(readlink -f $(command -v bash)) ~/claude")
    on(b, "tmux new-session -d -s work -n agent '~/claude -c \"read -r x\"'")
    on(b, "tmux set -p -t work:agent @claude ask")

with subtest("a: the bar's tmux.conf with a client, and Daneel sees b's pane"):
    on(a, "tmux -f /etc/daneel-test/tmux.conf new-session -d -s main -n here -x 120 -y 30")
    on(a, "tmux -L outer -f /dev/null new-session -d -s o -x 120 -y 32 'env -u TMUX TERM=xterm-256color tmux attach -t main'")
    a.wait_until_succeeds("su - alice -c \"tmux list-clients -F '#{client_name}'\" | grep -q .", timeout=20)
    rc, out = a.execute(f"su - alice -c {q(daneel + ' --json ls')}")
    print(out[:3000])
    assert rc == 0, f"daneel ls ended with {rc}"
    listed = json.loads(out)
    found = [(h["server"], p) for h in listed["data"]["hosts"] if h.get("host") == "b"
             for p in h.get("panes", []) if p.get("window_name") == "agent"]
    assert found, "b's agent pane is not listed"
    server, pane = found[0]
    target = f"b {server['pid']}-{server['start_time']} {pane['pane_id']}"
    open_b()

with subtest("a has a tab of b: its chip, its name and that it asks"):
    a.wait_until_succeeds(remote_tabs("#{@daneel_host}") + " | grep -qx b", timeout=20)
    a.wait_until_succeeds(remote_tabs("#{pane_title}") + " | grep -qx 'ask|agent'", timeout=20)
    drawn = tab("#{T:window-status-format}")
    print(drawn)
    assert "b" in drawn and "agent" in drawn and "!" in drawn, drawn

with subtest("b's state reaches a's tab"):
    on(b, "tmux set -p -t work:agent @claude done")
    a.wait_until_succeeds(remote_tabs("#{pane_title}") + " | grep -qx 'done|agent'", timeout=20)
    drawn = tab("#{T:window-status-format}")
    assert "✓" in drawn, repr(drawn)

with subtest("b keeps a view session while a looks, and only then; b's own window stays"):
    b.succeed("su - alice -c \"tmux list-sessions -F '#{session_name}'\" | grep -q '^_dnl_'")
    on(a, "tmux kill-window -t " + tab("#{window_id}"))
    b.wait_until_fails("su - alice -c \"tmux list-sessions -F '#{session_name}'\" | grep -q '^_dnl_'", timeout=20)
    b.succeed("su - alice -c \"tmux list-windows -t work -F '#{window_name}'\" | grep -qx agent")

with subtest("the pane on b ends: a's tab goes, and a's own stay"):
    open_b()
    a.wait_until_succeeds(remote_tabs("#{@daneel_host}") + " | grep -qx b", timeout=20)
    on(b, "tmux kill-window -t work:agent")
    a.wait_until_fails(remote_tabs("#{@daneel_host}") + " | grep -qx b", timeout=20)
    a.succeed("su - alice -c \"tmux list-windows -t main -F '#{window_name}'\" | grep -qx here")

with subtest("D15: twelve views of b at once: each shows its pane or says why, and ls still answers"):
    # the subtest before ended b's last window, and with it its server
    for i in range(12):
        make = "new-session -d -s work" if i == 0 else "new-window -d -t work"
        on(b, f"tmux {make} -n v{i} 'printf \"VIEW {i}\"; exec cat'")
        on(b, f"tmux set -p -t work:v{i} @claude busy")
    a.wait_until_succeeds(f"su - alice -c {q(daneel + ' --json ls')} | grep -o '\"window_name\":\"v[0-9]*\"' | sort -u | wc -l | grep -qx 12", timeout=30)
    listed = json.loads(on(a, daneel + " --json ls"))
    views = [(h["server"], p) for h in listed["data"]["hosts"] if h.get("host") == "b"
             for p in h.get("panes", []) if p.get("window_name", "").startswith("v")]
    assert len(views) == 12, views
    env = "TMUX=$(tmux display -p '#{socket_path},#{pid},0') DANEEL_CLIENT=$(tmux list-clients -F '#{client_name}' | head -1)"
    # all twelve opened one right after the other: their ssh connections start together
    opens = " ; ".join(f"{daneel} open b {s['pid']}-{s['start_time']} {p['pane_id']} 2>&1; echo rc=$?" for s, p in views)
    print(on(a, f"{env} sh -c {q(opens)}"))

    def twelve(_: bool) -> bool:
        tabs = a.succeed(f"su - alice -c {q('tmux list-windows -t main -F ' + q(chr(35) + '{window_index} ' + chr(35) + '{@daneel_host} ' + chr(35) + '{pane_title} ' + chr(35) + '{pane_dead}'))}")
        print(tabs)
        return [t.split(" ")[1] for t in tabs.split("\n") if t].count("b") == 12

    retry(twelve, timeout_seconds=30)

    def settled(_: bool) -> bool:
        titles = a.succeed(remote_tabs("#{pane_title}")).split("\n")
        titles = [t for t in titles if t]
        # the state shows only for a pane whose program is an agent (VIEW_TITLE); these run cat, so a view that connected has its window's name
        shown = [t for t in titles if t.partition("|")[2].startswith("v")]
        said = [t for t in titles if t == "off|b"]
        print(f"{len(shown)} shown, {len(said)} said why, of {len(titles)}")
        return len(titles) == 12 and len(shown) + len(said) == 12

    retry(settled, timeout_seconds=60)
    shown = [t for t in a.succeed(remote_tabs("#{pane_title}")).split("\n") if t.partition("|")[2].startswith("v")]
    print(f"D15 measured: {len(shown)} of 12 views connected at once")
    rc, out = a.execute(f"su - alice -c {q(daneel + ' --json ls')}")
    assert rc == 0 and '"host":"b","ok":true' in out.replace(" ", ""), out[:2000]
