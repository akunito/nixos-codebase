#!/usr/bin/env bash
# Runs ON THE NAS as root (sudo bash -s). Router-mode eviction test on port 8095, then cleanup.
set -uo pipefail
IMG="ghcr.io/ggml-org/llama.cpp@sha256:6bbf1bd33f7f5e12bbeb6d6f08c1df30367bb03727521bc222e286ee083eb5e3"   # = lib/defaults.nix llamaServerDockerImage
echo "image: $IMG"
M=/var/lib/llama-server/models; INI=/var/lib/llama-server/router-test.ini
cat > $INI <<INI
version = 1
[*]
ngl = 999
fa = on
[decider]
model = $M/pplx-decider-27B-Artemis-15.3GB.gguf
c = 16384
ub = 4096
b = 4096
[l4d]
model = $M/llm4decompile-9b-v2.Q8_0.gguf
c = 16384
INI
docker rm -f llama-router-test >/dev/null 2>&1
docker run --rm -d --name llama-router-test --device nvidia.com/gpu=all -v /var/lib/llama-server:/var/lib/llama-server \
  -p 127.0.0.1:8095:8095 "$IMG" --host 0.0.0.0 --port 8095 --models-preset $INI --models-max 1 >/dev/null
for i in $(seq 1 60); do curl -sf http://127.0.0.1:8095/models >/dev/null && break; sleep 1; done
V() { nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits; }
L() { curl -s http://127.0.0.1:8095/models | tr -d '\n ' | grep -o '"id":"[^"]*"\|"value":"[^"]*"' | tr '\n' ' '; }
echo "start: models=$(L) vram=$(V)"
SO='{"state":"Ticket: the app crashes when I open invoices, demo in two hours!","questions":{"topic":{"type":"choice","instructions":"Topic?","criteria":{"bug":null,"billing":null}}}}'
# 2026-12-08 (AINF-659): laya/kev-9b were deleted; decider (systemone) + l4d (raw completion) evict each other.
for m in decider l4d; do
  body=$(printf '%s' "$SO" | sed "s/^{/{\"model\":\"$m\",/")
  ep=/v1/systemone; [ "$m" = l4d ] && { ep=/v1/completions; body="{\"model\":\"l4d\",\"prompt\":\"int f(int a){return a+1;}\",\"max_tokens\":16}"; }
  t=$(date +%s.%N); r=$(curl -s -w ' HTTP%{http_code}' --max-time 180 http://127.0.0.1:8095$ep -H 'content-type: application/json' -d "$body")
  echo "request $m: $(printf '%.1f' $(echo "$(date +%s.%N)-$t"|bc))s ${r: -8} answer=$(echo "${r% HTTP*}" | grep -o '"choice":"[^"]*"\|"message":"[^"]*"' | head -1) models=$(L) vram=$(V)"
done
r=$(curl -s -X POST http://127.0.0.1:8095/models/unload -H 'content-type: application/json' -d '{"model":"l4d"}'); sleep 3
echo "unload l4d: $r models=$(L) vram=$(V)"
r=$(curl -s -X POST http://127.0.0.1:8095/models/load -H 'content-type: application/json' -d '{"model":"decider"}'); sleep 5
echo "load decider: $r models=$(L) vram=$(V)"
docker rm -f llama-router-test >/dev/null 2>&1; rm -f $INI
echo "cleanup done vram=$(V)"
