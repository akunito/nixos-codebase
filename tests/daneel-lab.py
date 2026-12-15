start_all()
host.wait_for_unit("sshd.service")
client.wait_for_unit("sshd.service")
host.wait_for_unit("user@1663.service")
# every call bounded: a hung ssh fails the test instead of holding it to the global timeout
ssh = "timeout 30 ssh -o ConnectTimeout=10 -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o IdentitiesOnly=yes -o IdentityAgent=none"

def as_(key, cmd, user="daneellab"):
    return f"{ssh} -i /root/{key} {user}@host {cmd}"

def tunnel(key, port, user="daneellab"):
    # A refused -L shows only when something goes through it (the server refuses the channel, not the listen): read the far sshd's banner.
    # In the foreground of one command, killed after: an `ssh -f` left behind kept a later command of the driver from returning.
    return client.succeed(
        f"{ssh} -i /root/{key} -N -L {port}:127.0.0.1:22 {user}@host </dev/null >/dev/null 2>&1 & p=$!; "
        f"for i in $(seq 50); do (exec 3<>/dev/tcp/127.0.0.1/{port}) 2>/dev/null && break; sleep 0.1; done; "  # sleep: until the listen is up
        f"b=$(timeout 5 bash -c 'exec 3<>/dev/tcp/127.0.0.1/{port}; head -c 4 <&3' 2>/dev/null); kill $p; wait $p; echo \"$b\""
    ).strip() == "SSH-"

with subtest("the account: its own group, no other, sh"):
    out = host.succeed("id daneellab")
    assert "gid=1663(daneellab)" in out and "groups=1663(daneellab)" in out, out
    assert host.succeed("getent passwd daneellab").strip().endswith(":/bin/sh")
    host.succeed("test -e /var/lib/systemd/linger/daneellab")

with subtest("its tmux server and session, by linger"):
    host.wait_until_succeeds("systemctl --user -M daneellab@ is-active daneel-lab-tmux")
    host.succeed("runuser -u daneellab -- env XDG_RUNTIME_DIR=/run/user/1663 /etc/profiles/per-user/daneellab/bin/tmux has-session -t lab")
    assert host.succeed("runuser -u daneellab -- env XDG_RUNTIME_DIR=/run/user/1663 /etc/profiles/per-user/daneellab/bin/tmux show -gv exit-empty").strip() == "off"

with subtest("what sshd and the keys file say for it"):
    # the tunnels below would pass with restrict alone: the Match block's own values
    # this OpenSSH prints the keywords in their own case ("DisableForwarding yes")
    out = host.succeed("sshd -T -C user=daneellab,host=x,addr=192.0.2.1").lower()
    for want in ["disableforwarding yes", "authorizedkeysfile /etc/ssh/authorized_keys.d/%u", "permituserrc no", "permittunnel no"]:
        assert want in out, (want, out)
    def keysfile(conf):
        return [l for l in conf.splitlines() if l.startswith("authorizedkeysfile ")]
    assert keysfile(out) == ["authorizedkeysfile /etc/ssh/authorized_keys.d/%u"], keysfile(out)
    owner = keysfile(host.succeed("sshd -T -C user=owner,host=x,addr=192.0.2.1").lower())
    assert len(owner) == 1 and ".ssh/authorized_keys" in owner[0], owner
    host.succeed("grep -q '^restrict,command=\"/nix/store/[a-z0-9]*-daneel-agent/bin/daneel-agent forced\" ' /etc/ssh/authorized_keys.d/daneellab")

with subtest("the poller's key: hello and snapshot, nothing else"):
    out = client.succeed(as_("poller", "'daneel-agent hello 1'"))
    assert out.startswith("DANEEL 1 ") and " UP " in out, out  # the lab server, seen through the forced command
    # the agent says its revision (system/app/daneel-lab.nix puts it in): 0.0.0-<7 hex>, not the file's 0.0.0
    import re
    assert re.match(r"DANEEL 1 0\.0\.0-[0-9a-f]{7} ", out), out
    out = client.succeed(as_("poller", "'daneel-agent snapshot abc123'"))
    assert "abc123" in out and "lab" in out, out
    for cmd in ["id", "'daneel-agent view lab 0'", "'daneel-agent history a b'", "'sh -c id'", "'daneel-agent hello 1; id'"]:
        out = client.fail(as_("poller", cmd) + " 2>&1")
        assert "uid=" not in out, (cmd, out)
    assert not tunnel("poller", 7001)

with subtest("the view key: a shell, no forwarding"):
    assert "daneellab" in client.succeed(as_("view", "id -un"))
    assert not tunnel("view", 7002)
    # refused at once (an allowed -R would sit in -N until timeout killed it)
    out = client.succeed(f"{ssh} -i /root/view -o ExitOnForwardFailure=yes -N -R 7003:127.0.0.1:22 daneellab@host </dev/null 2>&1 || true")
    assert "remote port forwarding failed" in out, out
    # the owner keeps forwarding (the Match block is the lab's alone) and the login
    assert tunnel("owner", 7004, "owner")
    client.fail(as_("extra", "true"))

with subtest("the account cannot add a key of its own"):
    client.succeed(as_("view", "'mkdir -p .ssh && cat >> .ssh/authorized_keys'") + " < /root/extra.pub")
    client.fail(as_("extra", "true"))

with subtest("nothing the account writes runs before the forced command"):
    # bash sources ~/.bashrc for an ssh command (nixpkgs builds it with SSH_SOURCE_BASHRC), not when it runs as sh; the others are no
    # start files of sh -c, written to be sure
    for f in [".bashrc", ".profile", ".zshenv", ".shrc"]:
        client.succeed(as_("view", f"'echo \"touch /tmp/ran-{f[1:]}\" > {f}'"))
    host.succeed("rm -f /tmp/ran-*")
    client.succeed(as_("poller", "'daneel-agent hello 1'"))
    host.fail("ls /tmp/ran-* 2>/dev/null | grep .")

with subtest("no network but loopback and replies"):
    host.succeed("iptables -S OUTPUT | grep -- '--uid-owner 1663 -j daneel-lab-out'")
    host.succeed("ip6tables -S OUTPUT | grep -- '--uid-owner 1663 -j daneel-lab-out'")
    tcp = "timeout 5 bash -c 'exec 3<>/dev/tcp/{}/22'"
    host.fail("runuser -u daneellab -- " + tcp.format("client"))
    host.succeed("runuser -u owner -- " + tcp.format("client"))
    host.succeed("runuser -u daneellab -- " + tcp.format("127.0.0.1"))
    # a reload rebuilds the rules once
    host.succeed("systemctl reload firewall")
    assert host.succeed("iptables -S OUTPUT | grep -c daneel-lab-out").strip() == "1"
    host.fail("runuser -u daneellab -- " + tcp.format("client"))
    # a connection the account opened while the rules were down dies when they are back (--ctdir REPLY; re-audit A)
    # no window: the rules stay through a stop of the firewall (re-audit A; NixOS's stop never touches OUTPUT)
    host.succeed("systemctl stop firewall")
    host.succeed("iptables -S OUTPUT | grep -- '--uid-owner 1663 -j daneel-lab-out'")
    host.fail("runuser -u daneellab -- " + tcp.format("client"))
    host.succeed("systemctl start firewall")
    assert host.succeed("iptables -S OUTPUT | grep -c daneel-lab-out").strip() == "1"

with subtest("out of /mnt and of the nix daemon"):
    for d in ["/mnt", "/nix/var/nix/daemon-socket"]:
        assert "user:daneellab:---" in host.succeed(f"getfacl -p {d}"), d
    host.fail("runuser -u daneellab -- ls /mnt/backups")
    host.fail("runuser -u daneellab -- touch /mnt/backups/x")
    host.succeed("runuser -u owner -- touch /mnt/backups/x")
    host.fail("runuser -u daneellab -- nix store ping --store daemon")
    host.succeed("runuser -u owner -- nix store ping --store daemon")

with subtest("its slice is capped"):
    out = host.succeed("systemctl show user-1663.slice -p MemoryMax -p TasksMax -p CPUQuotaPerSecUSec")
    assert "MemoryMax=4294967296" in out and "TasksMax=512" in out and "CPUQuotaPerSecUSec=2s" in out, out
