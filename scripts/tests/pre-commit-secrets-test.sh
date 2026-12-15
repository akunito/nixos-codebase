#!/usr/bin/env bash
# Runs scripts/git-hooks/pre-commit against single staged files in a throwaway git repo (no clone of
# this one: only .gitleaks.toml is copied, so Check 9 runs with the real config). Synthetic values only.
# Usage: scripts/tests/pre-commit-secrets-test.sh
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
HOOK=${HOOK:-"$ROOT/scripts/git-hooks/pre-commit"}
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
cd "$T"
git init -q .
git config user.email t@t; git config user.name t; git config commit.gpgsign false
cp "$ROOT/.gitleaks.toml" .
git add .gitleaks.toml && git commit -qm init --no-verify

pass=0; fail=0
# expect: 0 = hook must let it through, 1 = hook must block. $2 = file body.
run() {
    local expect=$1 name=$2 body=$3 rc=0 out
    printf '%s\n' "$body" > case.nix
    git add case.nix
    out=$(bash "$HOOK" 2>&1) || rc=$?
    git rm -q --cached case.nix; rm -f case.nix
    if [ "$rc" -eq "$expect" ]; then
        pass=$((pass + 1))
        echo "ok   [$expect] $name$( [ "$rc" -eq 0 ] || echo "$out" | grep -oE '(API key pattern|Possible secret assignment|Literal password|gitleaks|PLAINTEXT)' | sort -u | tr '\n' ' ' | sed 's/^/ :: /')"
    else
        fail=$((fail + 1)); echo "FAIL [want $expect got $rc] $name"; echo "$out" | sed 's/^/     /'
    fi
}

# --- must pass (AINF-604 + earlier indirections, regression guard) ---
run 0 "litellm master_key os.environ, indented, ;"  '        master_key = "os.environ/LITELLM_MASTER_KEY";'
run 0 "os.environ without ;"                        'api_key = "os.environ/OPENAI_API_KEY"'
run 0 "password = os.environ (Checks 3 and 4)"      '  password = "os.environ/REDIS_PASSWORD";'
run 0 "os.environ, trailing spaces"                 'api_key = "os.environ/AZURE_API_KEY" ;  '
run 0 "\$ENV_VAR reference"                         'api_token = "$CLOUDFLARE_API_TOKEN_VALUE";'
run 0 "\${var} interpolation"                       'api_key = "${cfg.apiKeyFileName}";'
run 0 "/etc/secrets path (AINF-565)"                'cryptKey = "/etc/secrets/babydocs-git-crypt";'
run 0 "secrets.* reference"                         'apiKey = secrets.litellmMasterKey;'
run 0 "os.environ interpolated (litellm.nix:92)"    'else "os.environ/${m.envVar}";'

# --- must block ---
run 1 "literal master_key"                          '  master_key = "sk-litellm-9fQ2xLr7Tb3mWp";'
run 1 "os.environ + trailing comment secret"        'master_key = "os.environ/LITELLM_MASTER_KEY"; # r3alS3cretValue99'
run 1 "os.environ lower-case tail"                  'master_key = "os.environ/q9fX2LrT7b3mWpZk";'
run 1 "os.environ mixed-case tail"                  'master_key = "os.environ/LITELLM_Kx9fq2Lr7Tb3";'
run 1 "os.environ dashed tail"                      'password = "os.environ/X-9fq2Lr7Tb3mWp";'
run 1 "os.environ space + secret"                   'master_key = "os.environ/LITELLM_MASTER_KEY r3alS3cretValue99";'
run 1 "os.environ 65-char name, no _"                  "master_key = \"os.environ/A$(printf 'B%.0s' {1..64})\";"
run 1 "os.environ then 2nd literal on same line"    'a = "os.environ/FOO"; api_key = "r3alS3cretValue99xyz";'
run 1 "os.environ + concatenated literal"           'master_key = "os.environ/FOO" + "r3alS3cretValue99";'
run 1 "os.environ + upper-case base32 value"       'totp_secret = "os.environ/JBSWY3DPEHPK3PXPJBSWY3DPEHPK3PXP";'
run 1 "os.environ + upper-case hex value"          'api_key = "os.environ/AB12CD34EF56AB12CD34EF56AB12CD34";'
run 1 "os.environ name without underscore"         'master_key = "os.environ/LITELLMMASTERKEY";'
run 1 "os.environ leading underscore"              'master_key = "os.environ/_LITELLM_MASTER_KEY";'
run 1 "OS.ENVIRON upper-case prefix"                'master_key = "OS.ENVIRON/LITELLM_MASTER_KEY";'
run 1 "literal password (Check 4)"                  'password = "hunter2xyz";'
run 1 "literal token"                               'api_token = "q9fX2LrT7b3mWpZk";'
run 1 "/etc/secrets + trailing comment (AINF-565)"  'apiKey = "/etc/secrets/x"; # r3alS3cretValue99'

echo "pre-commit-secrets-test: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
