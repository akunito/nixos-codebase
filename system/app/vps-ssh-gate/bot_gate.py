"""Forced command of the VPS bots' key on the NAS: runs only the commands akucraft-bot.py and infra-bot.py send.

Nothing reaches a shell: the line is parsed with shlex and an argv is exec'd. decide() is pure, tested by test_bot_gate.py.
"""
import json
import os
import re
import shlex
import subprocess
import sys

NAME = re.compile(r"[a-z0-9][a-z0-9.-]{0,63}\Z")
FORMATS = ("{{.State.Health.Status}}", "{{.Name}} {{.State.Health.Status}}")


def decide(line, c):
    """(argv, cwd) to run, or None."""
    try:
        t = shlex.split(line)
    except ValueError:
        return None
    dh, docker, sw = "DOCKER_HOST=" + c["docker_host"], c["docker"], c["sw"]
    if t[:2] == [dh, "docker"]:
        t = t[2:]
        if t[:2] == ["inspect", "-f"] and len(t) > 3 and t[2] in FORMATS and all(x in c["containers"] for x in t[3:]):
            return [docker, *t], None
        if len(t) == 4 and t[0] == "exec" and t[1] in c["containers"] and t[2] == "rcon-cli" and t[3] and not t[3].startswith("-"):
            return [docker, *t], None
        return None
    if len(t) >= 7 and t[0] == "cd" and t[1] in c["dirs"] and t[2:6] == ["&&", dh, "docker", "compose"]:
        if t[6:] in (["up", "-d"], ["down"]):
            return [docker, "compose", *t[6:]], t[1]
        return None
    if t[:1] == [sw + "/nas-svc"]:
        if t[1:] == ["list"] or (len(t) == 3 and t[1] in ("status", "start", "stop") and NAME.match(t[2])):
            return t, None
        return None
    if t[:3] == ["sudo", "-n", sw + "/infra-restart"]:
        if len(t) in (4, 5) and t[3] in ("docker-rootless", "docker-rootful") and t[4:] in ([], ["--check"]):
            return [c["sudo"], *t[1:]], None
        return None
    if t[:5] == ["sudo", "-n", sw + "/ai", "preset", "set"] and len(t) == 6 and NAME.match(t[5]):
        return [c["sudo"], *t[1:]], None
    return None


def main():
    with open(sys.argv[1]) as f:
        c = json.load(f)
    line = os.environ.get("SSH_ORIGINAL_COMMAND", "")
    d = decide(line, c)
    if d is None:
        subprocess.run([c["logger"], "-t", "vps-ssh-gate", "-p", "auth.warning", "--", "refused: " + repr(line[:200])], check=False)
        sys.exit("vps-ssh-gate: command not allowed")
    argv, cwd = d
    if cwd:
        os.chdir(cwd)
    os.environ["DOCKER_HOST"] = c["docker_host"]
    os.execv(argv[0], argv)


if __name__ == "__main__":
    main()
