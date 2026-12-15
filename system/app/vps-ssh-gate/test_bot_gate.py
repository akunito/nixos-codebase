"""python3 -I system/app/vps-ssh-gate/test_bot_gate.py"""
import importlib.util
import pathlib
import shlex

spec = importlib.util.spec_from_file_location("bot_gate", pathlib.Path(__file__).with_name("bot_gate.py"))
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
D = "unix:///run/user/1000/docker.sock"
S = "/run/current-system/sw/bin"
G = "/mnt/ssdpool/docker/compose/gameservers/akucraft-solo"
C = {"docker_host": D, "docker": S + "/docker", "sudo": "/run/wrappers/bin/sudo", "sw": S, "logger": "x",
     "containers": ["minecraft", "minecraft-solo"], "dirs": [G]}
P = "DOCKER_HOST=" + D + " "
# Built the way the bots build them (akucraft-bot.py dcmd/rcon/compose, infra-bot.py run_restart/svc_run/ai_confirmed).
OK = [
    P + "docker inspect -f {{.State.Health.Status}} minecraft",
    P + "docker inspect -f " + shlex.quote("{{.Name}} {{.State.Health.Status}}") + " minecraft minecraft-solo",
    P + "docker exec minecraft rcon-cli list",
    P + "docker exec minecraft rcon-cli " + shlex.quote("say hi; $(id) `id` \"x\" it's | & > /tmp/x"),
    f"cd {G} && {P}docker compose up -d", f"cd {G} && {P}docker compose down",
    "sudo -n " + S + "/infra-restart docker-rootless --check", "sudo -n " + S + "/infra-restart docker-rootful",
    S + "/nas-svc list", S + "/nas-svc start akucraft-solo", S + "/nas-svc status romm", S + "/nas-svc stop unifi",
    "sudo -n " + S + "/ai preset set qwen4-128k",
]
BAD = [
    "", "id", "sh -c id", "'", "bash", "internal-sftp", "rsync --server . /",
    P + "docker run -v /:/h alpine id", P + "docker exec minecraft sh -c id", P + "docker exec minecraft rcon-cli -h",
    P + "docker exec -u 0 minecraft rcon-cli list", P + "docker exec other rcon-cli list", P + "docker exec minecraft rcon-cli list; id",
    P + "docker inspect -f {{json .Config.Env}} minecraft", P + "docker inspect minecraft", P + "docker inspect -f {{.State.Health.Status}}",
    "DOCKER_HOST=unix:///var/run/docker.sock docker exec minecraft rcon-cli list", "docker exec minecraft rcon-cli list",
    f"cd {G}/.. && {P}docker compose up -d", f"cd /tmp && {P}docker compose up -d", f"cd {G} && {P}docker compose run x",
    f"cd {G} && {P}docker compose up -d; id", f"cd {G} && {P}docker compose -f /tmp/x up -d", f"cd {G} && id",
    S + "/nas-svc seed", S + "/nas-svc start ../x", S + "/nas-svc list x", S + "/nas-svc", "nas-svc list", S + "/nas-svc start a\nb",
    "sudo -n " + S + "/ai preset set a b", "sudo -n " + S + "/ai preset set -x", "sudo -n " + S + "/ai preset set 'a;id'",
    "sudo -n " + S + "/infra-restart docker-rootless --check x", "sudo -n " + S + "/infra-restart", "sudo -n id", "sudo id",
    "sudo -n " + S + "/infra-restart x",
]
for x in OK:
    assert m.decide(x, C), "refused: " + x
for x in BAD:
    assert m.decide(x, C) is None, "allowed: " + x
assert m.decide(OK[3], C)[0][-1] == "say hi; $(id) `id` \"x\" it's | & > /tmp/x"
assert all(m.decide(x, C)[0][0].startswith("/") for x in OK)
print("ok", len(OK), len(BAD))
