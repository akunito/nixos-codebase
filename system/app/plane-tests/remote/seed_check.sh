#!/usr/bin/env bash
# QA seed contract (APLANE-10): what the E2E/API tests rely on. Run by seed-qa.sh
# after every seed; also usable alone. Talks to dev over HTTPS like a browser would.
source "$(dirname "$0")/common.sh"

creds=$DEV_DIR/qa-credentials.env
manifest=$DEV_DIR/qa-manifest.json
base=${PT_DEV_URL:-https://plane-dev.local.akunito.com}
[ -r "$creds" ] && [ -r "$manifest" ] || die "no seed yet (run: run.sh seed)"

fails=0
pass() { echo "PASS $*"; }
fail() { echo "FAIL $*"; fails=$((fails + 1)); }

# login USER → cookie jar path (real password sign-in through the web auth endpoint)
login() {
  local jar csrf loc
  jar=$(mkenv)
  csrf=$(curl -fsS -c "$jar" -b "$jar" "$base/auth/get-csrf-token/" | python3 -c 'import json,sys; print(json.load(sys.stdin)["csrf_token"])')
  loc=$(curl -sS -o /dev/null -w '%{redirect_url}' -c "$jar" -b "$jar" -H "Referer: $base/" \
    --data-urlencode "csrfmiddlewaretoken=$csrf" --data-urlencode "email=$1@plane-tests.invalid" \
    --data-urlencode "password=$(envval "$creds" PT_QA_PASSWORD)" "$base/auth/sign-in/")
  case "$loc" in *error_code*|"") echo "LOGIN-FAILED $loc" >&2; return 1 ;; esac
  printf '%s' "$jar"
}
get() { curl -fsS -b "$1" -H "Referer: $base/" "$base$2"; }

for u in qa-alice qa-bob qa-carol qa-guest; do
  if jar=$(login "$u" 2>/dev/null) && [ "$(get "$jar" /api/users/me/ | python3 -c 'import json,sys; print(json.load(sys.stdin)["email"])')" = "$u@plane-tests.invalid" ]; then
    pass "C01-password-login $u"
  else
    fail "C01-password-login $u"
  fi
done

alice=$(login qa-alice)
bob=$(login qa-bob)

py() { python3 -c "$1"; }
names=$(get "$alice" /api/workspaces/qa/projects/ | py 'import json,sys; print(" ".join(sorted(p["identifier"] for p in json.load(sys.stdin))))')
[ "$names" = "QAA QAB QAG" ] && pass "C02-qa-projects-exact $names" || fail "C02-qa-projects-exact got: $names"

members=$(get "$alice" /api/workspaces/qa/members/ | py 'import json,sys; d=json.load(sys.stdin); print(" ".join(sorted(m["member"]["display_name"] for m in d)))')
[ "$members" = "qa-alice qa-bob qa-carol qa-guest" ] && pass "C03-no-bot-members" || fail "C03-no-bot-members got: $members"

bob_member=$(get "$bob" /api/workspaces/qa/projects/ | py 'import json,sys; print(" ".join(sorted(p["identifier"] for p in json.load(sys.stdin) if p.get("member_role"))))')
[ "$bob_member" = "QAA QAB" ] && pass "C04-bob-not-in-gamma" || fail "C04-bob-not-in-gamma member of: $bob_member"

read -r qaa_id archived_id locked_id < <(py "import json; m=json.load(open('$manifest')); w=m['workspaces']['qa']; p=w['projects']['QAA']; print(p['id'], p['archived_issue'], w['views']['QA Locked'])")
n=$(get "$alice" "/api/workspaces/qa/projects/$qaa_id/issues/?per_page=100&cursor=100:0:0" | py 'import json,sys; d=json.load(sys.stdin); r=d.get("results", d); print(len(r) if isinstance(r, list) else sum(len(v.get("results", [])) for v in r.values()))')
[ "$n" = 11 ] && pass "C05-alpha-11-active-items (1 archived)" || fail "C05-alpha-11-active-items got $n"

locked=$(get "$alice" "/api/workspaces/qa/views/$locked_id/" | py 'import json,sys; print(json.load(sys.stdin).get("is_locked"))')
[ "$locked" = True ] && pass "C06-locked-view" || fail "C06-locked-view is_locked=$locked"

token_n=$(curl -fsS -H "X-API-Key: $(envval "$creds" PT_QA_TOKEN_ALICE)" "$base/api/v1/workspaces/qa/projects/" \
  | py 'import json,sys; d=json.load(sys.stdin); print(len(d.get("results", d)))')
[ "$token_n" = 3 ] && pass "C07-alice-api-token" || fail "C07-alice-api-token saw $token_n projects"

orphans=$(docker exec -i -w /app/backend "$DEV_AIO" python manage.py shell 2>/dev/null <<'PY' | tail -1
from plane.db.models import User, Workspace
print(sum(1 for b in User.objects.filter(is_bot=True, username__startswith="bot_user_") if not Workspace.all_objects.filter(id=b.username[9:]).exists()))
PY
)
[ "$orphans" = 0 ] && pass "C08-no-orphan-seed-bots" || fail "C08-no-orphan-seed-bots $orphans"

# ---------------------------------------------------------------- inventory (APLANE-62)
# Mandatory when dev's image has the shopping app (from its tag, as the seed decides), absent otherwise.
# Seeded counts: to buy = Milk, Detergent, Wipes, Nappies, Protein, Mulch, Bread (pinned and needed: counted since
# APLANE-77); Eggs pinned not needed, Salt not needed, Nappy cream ok, Vitamin D and Magnesium covered by their orders.
if ! inv_expect=$(expect_shopping "$(image_tag "$DEV_DIR")" "$GATE_REPO"); then
  fail "C09-inventory-workspace-as-expected cannot tell: $inv_expect"
else
  inv_seeded=$(py "import json; print('yes' if 'qa-inv' in json.load(open('$manifest'))['workspaces'] else 'no')")
  [ "$inv_seeded" = "$inv_expect" ] && pass "C09-inventory-workspace-as-expected ($inv_expect)" \
    || fail "C09-inventory-workspace-as-expected image=$inv_expect seeded=$inv_seeded"
  if [ "$inv_seeded" = yes ]; then
    lists() { get "$1" "/api/workspaces/$2/inventory/lists/" | py 'import json,sys; print(" ".join(sorted(l["name"] for l in json.load(sys.stdin)["lists"])))'; }
    ana=$(login qa-inv-ana)
    bo=$(login qa-inv-bo)
    cy=$(login qa-inv-cy)
    gus=$(login qa-inv-gus)
    got=$(lists "$ana" qa-inv); [ "$got" = "Baby Garden Groceries Supplements" ] && pass "C10-inv-admin-lists" || fail "C10-inv-admin-lists got: $got"
    got=$(lists "$bo" qa-inv); [ "$got" = "Baby Groceries" ] && pass "C11-inv-member-sees-only-his-projects" || fail "C11-inv-member-sees-only-his-projects got: $got"
    got=$(lists "$cy" qa-inv); [ -z "$got" ] && pass "C12-inv-non-member-sees-nothing" || fail "C12-inv-non-member-sees-nothing got: $got"
    code=$(curl -s -o /dev/null -w '%{http_code}' -b "$gus" -H "Referer: $base/" "$base/api/workspaces/qa-inv/inventory/shopping-list/")
    [ "$code" = 403 ] && pass "C13-inv-guest-403" || fail "C13-inv-guest-403 got $code"
    got=$(get "$ana" /api/workspaces/qa-inv/inventory/shopping-list/ | py 'import json,sys; d=json.load(sys.stdin); print(d["count"], len(d["on_the_way"]), sum(o["overdue"] for o in d["on_the_way"]))')
    # Before APLANE-77 pinned rows were not counted and both were on the list: 6 (the seed records which rule).
    want=$(py "import json; print('7' if json.load(open('$manifest'))['workspaces']['qa-inv']['inventory'].get('pinned_needs') else '6')")
    [ "$got" = "$want 2 1" ] && pass "C14-inv-to-buy-and-on-the-way" || fail "C14-inv-to-buy-and-on-the-way count/on-the-way/overdue: $got"
    got=$(lists "$alice" qa); [ -z "$got" ] && pass "C15-inventory-off-in-qa" || fail "C15-inventory-off-in-qa got: $got"
    code=$(curl -s -o /dev/null -w '%{http_code} %{content_type}' -b "$ana" "$base/shopping/")
    grep -q '^200 text/html' <<<"$code" && get "$ana" /shopping/ | grep -q 'plane-shopping-shell' \
      && pass "C16-inv-shopping-shell" || fail "C16-inv-shopping-shell $code"
  fi
fi

if [ "$fails" -eq 0 ]; then echo "QA seed contract: OK"; else echo "QA seed contract: $fails FAILED" >&2; exit 1; fi
