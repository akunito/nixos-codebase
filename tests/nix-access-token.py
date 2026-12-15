# Test script of tests/nix-access-token.nix, which defines OLD.
import shlex

ROOT, USER = "/root/.config/nix/nix.conf", "/home/alice/.config/nix/nix.conf"
GOOD = "access-tokens = github.com=ghp_Example_123\n"

machine.wait_for_unit("multi-user.target")


def alice(command):
    return machine.succeed(f"su -l alice -c {shlex.quote(command)}")


def secrets(nix):
    machine.succeed("rm -rf /home/alice/.dotfiles /home/alice/.config /root/.config")
    alice("mkdir -p ~/.dotfiles/secrets; chmod 700 ~/.dotfiles; cat > ~/.dotfiles/secrets/domains.nix <<'E'\n" + nix + "\nE\nchmod 600 ~/.dotfiles/secrets/domains.nix")


def activate():
    machine.succeed("/run/current-system/activate 2>&1")


def read(path):
    return machine.execute(f"cat {path} 2>/dev/null")[1]


def works(what, happened):
    print(f"ATTACK {what}: {'worked' if happened else 'failed'}")
    assert happened == OLD, what


def good():
    assert read(ROOT) == GOOD and read(USER) == GOOD, read(ROOT) + read(USER)
    assert machine.succeed(f"stat -c '%U:%G %a' {ROOT} {USER}").split("\n")[:2] == ["root:root 600", "alice:users 600"]
    assert machine.succeed("stat -c '%U %a' /home/alice/.config/nix").strip() == "alice 700"


with subtest("the token gets to both"):
    secrets('{ githubAccessToken = "ghp_Example_123"; other = 1; }')
    activate()
    good()
    machine.succeed("su -l alice -c 'nix --extra-experimental-features nix-command config show access-tokens' | grep -q ghp_Example_123")

with subtest("and again at boot, where there is no daemon yet"):
    machine.succeed(f"rm -f {ROOT} {USER}; sync")
    machine.shutdown()
    machine.wait_for_unit("multi-user.target")
    good()

with subtest("no token, or a file that is locked: neither has one"):
    for nix in ('{ githubAccessToken = ""; }', "{ }", "\x00GITCRYPT\x00 x"):
        secrets('{ githubAccessToken = "ghp_Example_123"; }')
        activate()
        good()
        secrets_only = nix.replace("\x00", "@")
        alice(f"printf '%s' {shlex.quote(secrets_only)} > ~/.dotfiles/secrets/domains.nix")
        activate()
        assert read(ROOT) + read(USER) == "", nix

with subtest("a token with a line of its own"):
    secrets('let two = "x\\ntrusted-users = alice"; in { githubAccessToken = two; }')
    activate()
    works("a setting of root's", "trusted-users" in read(ROOT))

with subtest("a token that is a file of root's"):
    machine.succeed("echo onlyforroot > /etc/note; chmod 600 /etc/note")
    secrets('{ githubAccessToken = builtins.replaceStrings [ "\\n" ] [ "" ] (builtins.readFile /etc/note); }')
    activate()
    works("reading it", "onlyforroot" in read(USER))

with subtest("links in the home"):
    secrets('{ githubAccessToken = "ghp_Example_123"; }')
    machine.succeed("rm -rf /etc/victim; mkdir /etc/victim")
    alice("mkdir -p ~/.config; ln -s /etc/victim ~/.config/nix")
    machine.execute("/run/current-system/activate 2>&1")
    works("a directory of root's", machine.succeed("stat -c %U /etc/victim").strip() == "alice")
    secrets('{ githubAccessToken = "ghp_Example_123"; }')
    machine.succeed("rm -f /etc/pwn; echo old > /etc/pwn")
    alice("mkdir -p ~/.config/nix; ln -s /etc/pwn ~/.config/nix/nix.conf.tmp")
    machine.execute("/run/current-system/activate 2>&1")
    works("a file of root's", read("/etc/pwn") != "old\n")
    secrets("{ }")
    machine.succeed("mkdir -p /etc/victim; echo x > /etc/victim/nix.conf; chown -R root /etc/victim")
    alice("mkdir -p ~/.config; ln -s /etc/victim ~/.config/nix")
    activate()
    works("removing one", read("/etc/victim/nix.conf") == "")
