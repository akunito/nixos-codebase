#!/bin/bash
# block-nixos-rebuild.sh — PreToolUse hook (matcher Bash). Denies nixos-rebuild(-ng) switch/boot/test and
# switch-to-configuration, local or remote; deploys go through install.sh / dotfiles-deploy-now (reason below).
#
# DESIGN: RELAXATION-ONLY (2026-12-14, after three Opus audit rounds each found new escape classes in a parser that
# decided on its own). The verdict IS the old text matcher's (legacy_match, unchanged since 2026-11-17). The parser
# below can only turn an old DENY into ALLOW, and only when ALL of these hold:
#   1. the line parses with no odd state (unterminated quote/$(/${/backtick/heredoc, stray ")", unclosed "(", (( )),
#      <( ) / >( ), a heredoc body with $ or ` under an unquoted delimiter, a here-doc without delimiter, > 200 nesting);
#   2. every simple command (nested $( ) and backticks included) is a plain assignment (name ^[a-z][a-z0-9_]*$ but not
#      zsh tied/special path fpath cdpath module_path manpath mailpath psvar fignore watch: `path=/tmp/evil; git …`
#      resolves git from /tmp/evil in zsh; no $( ) unless itself allowed) or, after the wrappers sudo (only -n -E -H
#      -k, -u USER), env (only NAME=VAL, same name rule), time [-p], command (no options), an allow-listed tool:
#        git [-C DIR|--no-pager|-P] log|show|diff|grep with every option on gitreadopt()'s exact allow-list (so
#            abbreviations like --op= / --ext-dif / --textcon, --output, -O, --exec keep); git commit with options
#            only from gitcommitopt() and a -m/-F/--message=/--file= message, never under -C or sudo, and never on a
#            line that has a `cd` anywhere (a commit runs the hooks of the repo it lands in; rule 3 is what stops a
#            line from planting one, -C / cd would pick a repo planted earlier);
#        grep egrep fgrep, rg (no --pr* / --fi* / --ho* (--hostname-bin runs a binary), abbreviations included),
#        cat head tail wc ls jq pgrep cut tr
#        readlink basename dirname cd true echo, uniq (at most one operand), sort (short flags -[nrufhVsbdgiMRz],
#        -k, -t only), journalctl (-o/--o*= only with a format name), systemctl status|show|cat,
#        sed (no -i/-f/long options except --quiet; scripts limited to N[,M]p, $p, /re/p and one s<d>…<d>…<d>FLAGS
#            with FLAGS in [gpiI0-9]), printf (no -v); ugrep is NOT listed (--filter, --pager, --view run commands);
#        any --o* long option keeps on every tool but journalctl and git (both have their own lists);
#      a tool word is bare or under /run/current-system/sw/bin, /usr/bin, /bin; a $… or quoted command word keeps;
#   3. the line writes nothing: any > >> >| &> <> target other than a literal /dev/NAME keeps (sed -i, sort -o,
#      --output, uniq OUT, tee never pass rule 2); exec-capable words (eval trap flock xargs source . exec bash sh
#      ssh su tee cp mv dd install chmod at batch timeout nohup watch tmux parallel nix-shell …) never pass rule 2;
#   4. every occurrence of nixos-rebuild / switch-to-configuration in the line (counted after the old normalisation:
#      lowercase, quotes \ $ { } , dropped) lies inside a single-quoted, double-quoted (without $( ) inside) or $'…'
#      segment, or inside a heredoc body. Comments, unquoted words and ${…} text are not counted, so they keep.
# echo/printf to stdout are allowed (deviation from the brief, which asked for redirect-or-pipe only): with every
# other command allow-listed, nothing on the line can execute their output.
# Any failure (no gawk, 3 s timeout, verdict byte count != input, input > 200 KB) keeps the old verdict.
# Consequence: whatever the old hook missed is still missed (e.g. `nixos-rebuild $'\x73witch'`, `x=switch;
# nixos-rebuild $x`, `sh -c "$(curl …)"`, files written by an earlier tool call); the settings.json deny rules are
# the second layer. A regression against the old hook can only come from an allow-listed tool above.
# The reason goes in through --arg: inline in the jq program, its single quotes ('sudo dotfiles-deploy-now')
# ended the shell string, jq failed to compile and the hook exited 0 without denying (7ae38aca..2026-11-17).
# Test: scripts/tests/block-nixos-rebuild-test.sh (HOOK=… selects the file under test)

COMMAND=$(jq -r '.tool_input.command // empty' 2>/dev/null)
[ -z "$COMMAND" ] && exit 0

deny() {
  REASON="BLOCKED: bare nixos-rebuild switch is FORBIDDEN on ALL machines. It uses the WRONG hardware-configuration.nix and causes boot failures.

Use install.sh or autoSystemDeploy instead (AINF-509; never a git reset --hard in front):
  - Any remote node: ./deploy.sh --profile <PROFILE> (picks the path below)
  - Nodes with autoSystemDeploy (VPS, NAS, LAPTOP_A, LAPTOP_YOGA, DESK_A): ssh -A <user>@<IP> 'sudo dotfiles-deploy-now'  (VPS: ssh -A -p 56777 akunito@100.64.0.6)
  - DESK / LAPTOP_X13 / DESK_W11: ssh -A <user>@<IP> \"cd ~/.dotfiles && ./install.sh ~/.dotfiles <PROFILE> -s\" (-d on DESK_W11; Claude may run it; sudo -n true saying \"password required\" is a false negative)
  - Local: ./install.sh ~/.dotfiles <PROFILE> -s

Changes MUST be committed AND pushed FIRST (nodes deploy origin/main). -u ONLY when a flake.lock update is the task. Details: .claude/rules/deployment.md"
  jq -n --arg r "$REASON" '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $r}}'
  exit 0
}

# Old text matcher (pre-2026-12-14) = the verdict. Quotes, backslashes, $ { } , dropped and lines joined first:
# "switch", sw\itch, $'switch', sw{i,}tch and a backslash-newline before the verb slipped through (Opus audits
# 2026-11-17); other newlines become ';'.
legacy_match() {
  printf '%s' "$1" | sed -z 's/\\\n/ /g' | tr '\n' ';' | tr -d "\"'\\\\\$}{," \
    | grep -qiE 'nixos-rebuild(-ng)?([[:space:]]+[^|;&[:space:]]+)*[[:space:]]+(switch|boot|test)([[:space:]]|$)|switch-to-configuration'
}

legacy_match "$COMMAND" || exit 0

# Relaxation analyser: prints "RELAX <bytes>" only when rules 1-4 above all hold, else "KEEP <bytes>".
# No single quote anywhere in this awk program: it sits inside a single-quoted shell string.
# shellcheck disable=SC2016  # awk program, $ is awk's
AWK_PROG='
function bad() { BAD = 1; P = N + 1 }
function norm(s) { s = tolower(s); gsub(/\\\n/, " ", s); gsub(/["\047\\${},]/, "", s); return s }
function cnt(s,   n) { s = norm(s); n = 0; while (match(s, /nixos-rebuild|switch-to-configuration/)) { n++; s = substr(s, RSTART + RLENGTH) } return n }
function find(ch, from,   q) { for (q = from; q <= N; q++) if (substr(S, q, 1) == ch) return q; return 0 }
function add(s) { WV = WV s; INW = 1 }
function end_word(   n) {
  if (INW) {
    if (REDIRT) { REDIRT = 0; if (REDIRW) { REDIRW = 0; if (WV !~ /^\/dev\/[A-Za-z0-9_\/]+$/ || WV ~ /\.\./ || WDF) WRITES = 1 } }
    else { n = ++CW[CUR]; W[CUR, n] = WV; WD[CUR, n] = WDF; WQ[CUR, n] = WQF }
  }
  WV = ""; INW = 0; WDF = 0; WQF = 0
}
function newcmd(   k) { k = ++NCMAX; CW[k] = 0; HB[k] = 0; return k }
function end_cmd() { end_word(); if (CW[CUR] > 0 || HB[CUR]) CUR = newcmd() }
function nested(closer,   sCUR, sWV, sINW, sWDF, sWQF) {
  if (++NEST > 200) { bad(); return }
  sCUR = CUR; sWV = WV; sINW = INW; sWDF = WDF; sWQF = WQF
  WV = ""; INW = 0; WDF = 0; WQF = 0
  CUR = newcmd()
  parse(closer)
  CUR = sCUR; WV = sWV; INW = sINW; WDF = sWDF; WQF = sWQF; NEST--
}
function ansic(   st, c) {
  st = P; INW = 1; WQF = 1
  while (P <= N) {
    c = substr(S, P, 1)
    if (c == "\047") { MENT += cnt(substr(S, st, P - st)); add("?"); P++; return }
    if (c == "\\") { P += 2; continue }
    P++
  }
  bad()
}
function brace_end(   d, c, j) {
  d = 1
  while (P <= N) {
    c = substr(S, P, 1)
    if (c == "\\") { P += 2; continue }
    if (c == "\047") { j = find("\047", P + 1); if (!j) { bad(); break } P = j + 1; continue }
    if (c == "\"") { P++; dq(); continue }
    if (c == "$" && substr(S, P + 1, 1) == "(") { P += 2; nested(")"); continue }
    if (c == "`") { P++; nested("`"); continue }
    if (c == "{") d++
    else if (c == "}") { d--; if (!d) return P }
    P++
  }
  bad(); return N + 1
}
function dollar(   c2) {
  c2 = substr(S, P + 1, 1)
  if (c2 == "(" && substr(S, P + 2, 1) == "(") { bad(); return }
  if (c2 == "(") { P += 2; nested(")"); add("$"); WDF = 1; return }
  if (c2 == "{") { P += 2; P = brace_end() + 1; add("$"); WDF = 1; return }
  add("$"); WDF = 1; P++
}
# dq(): P just after the opening quote; counts mentions only when no $( ) / backtick is inside
function dq(   c, c2, st, nc) {
  st = P; nc = NCMAX; INW = 1; WQF = 1
  while (P <= N) {
    c = substr(S, P, 1)
    if (c == "\"") { if (NCMAX == nc) MENT += cnt(substr(S, st, P - st)); P++; return 1 }
    if (c == "\\") { c2 = substr(S, P + 1, 1); P += 2; if (c2 != "\n") add(c2); continue }
    if (c == "$") { dollar(); continue }
    if (c == "`") { P++; nested("`"); add("$"); WDF = 1; continue }
    add(c); P++
  }
  bad(); return 0
}
function heredoc_start(   dash, d, q, c, j) {
  dash = 0; if (substr(S, P, 1) == "-") { dash = 1; P++ }
  while (substr(S, P, 1) ~ /^[ \t]$/) P++
  d = ""; q = 0
  while (P <= N) {
    c = substr(S, P, 1)
    if (c ~ /^[ \t\n;&|<>()]$/) break
    if (c == "\047" || c == "\"") { j = find(c, P + 1); if (!j) { bad(); return } d = d substr(S, P + 1, j - P - 1); P = j + 1; q = 1; continue }
    if (c == "\\") { d = d substr(S, P + 1, 1); P += 2; q = 1; continue }
    d = d c; P++
  }
  if (d == "") { bad(); return }
  NPEND++; HDC[NPEND] = CUR; HDD[NPEND] = d; HDT[NPEND] = dash; HDQ[NPEND] = q
}
function read_heredocs(   h, body, j, line, cmp, found) {
  for (h = 1; h <= NPEND; h++) {
    body = ""; found = 0
    while (P <= N) {
      j = find("\n", P)
      if (j) { line = substr(S, P, j - P); P = j + 1 } else { line = substr(S, P); P = N + 1 }
      cmp = line; if (HDT[h]) sub(/^\t+/, "", cmp)
      if (cmp == HDD[h]) { found = 1; break }
      body = body line "\n"
    }
    if (!found) { bad(); return }
    if (!HDQ[h] && body ~ /[$`]/) { bad(); return }
    HB[HDC[h]] = 1; MENT += cnt(body)
  }
  NPEND = 0
}
function redir(   c) {
  end_word()
  if (substr(S, P, 3) == "<<<") { P += 3; return }
  if (substr(S, P, 2) == "<<") { P += 2; heredoc_start(); return }
  if (substr(S, P + 1, 1) == "(") { bad(); return }
  c = substr(S, P, 1); P++
  if (substr(S, P, 1) == "&") { P++; REDIRT = 1; return }
  if (c == ">" || substr(S, P, 1) == ">") REDIRW = 1
  REDIRT = 1
  while (P <= N && substr(S, P, 1) ~ /^[<>|]$/) P++
}
function parse(closer,   pd, c, c2, j) {
  pd = 0
  while (P <= N) {
    c = substr(S, P, 1)
    if (closer == "`" && c == "`") { end_cmd(); P++; return }
    if (c == ")") {
      if (pd > 0) { pd--; end_cmd(); P++; continue }
      if (closer == ")") { end_cmd(); P++; return }
      bad(); return
    }
    if (c == "(") { if (substr(S, P + 1, 1) == "(") { bad(); return } pd++; end_cmd(); P++; continue }
    if (c == " " || c == "\t" || c == "\r") { end_word(); P++; continue }
    if (c == "\n") { end_cmd(); P++; read_heredocs(); continue }
    if (c == "#" && !INW) { while (P <= N && substr(S, P, 1) != "\n") P++; continue }
    if (c == "\\") { c2 = substr(S, P + 1, 1); P += 2; if (c2 != "\n" && c2 != "") add(c2); continue }
    if (c == "\047") { j = find("\047", P + 1); if (!j) { bad(); return } MENT += cnt(substr(S, P + 1, j - P - 1)); add(substr(S, P + 1, j - P - 1)); WQF = 1; P = j + 1; continue }
    if (c == "\"") { P++; dq(); continue }
    if (c == "$") { if (substr(S, P + 1, 1) == "\047") { P += 2; ansic(); continue } dollar(); continue }
    if (c == "`") { P++; nested("`"); add("$"); WDF = 1; continue }
    if (c == ";" || c == "&" || c == "|") { end_cmd(); P++; while (substr(S, P, 1) ~ /^[;&|]$/) P++; continue }
    if (c == "<" || c == ">") { redir(); continue }
    add(c); P++
  }
  if (closer != "" || pd > 0 || NPEND > 0) { bad(); return }
  end_cmd()
}
function okname(a,   nm) { nm = a; sub(/=.*/, "", nm); return nm ~ /^[a-z][a-z0-9_]*$/ && nm !~ /^(path|cdpath|fpath|module_path|manpath|mailpath|psvar|fignore|watch)$/ }
function isassign(a) { return a ~ /^[A-Za-z_][A-Za-z0-9_]*=/ }
function sedscript(s,   d, i, n, c, fl) {
  if (s ~ /^([0-9]+(,([0-9]+|\$))?|\$)p$/ || s ~ /^\/[^\/\\]*\/p$/) return 1
  if (substr(s, 1, 1) != "s") return 0
  d = substr(s, 2, 1); if (d ~ /^[A-Za-z0-9\\\n ]$/ || d == "") return 0
  n = 0
  for (i = 3; i <= length(s); i++) { c = substr(s, i, 1); if (c == "\\") { i++; continue } if (c == d && ++n == 2) break }
  if (n < 2) return 0
  fl = substr(s, i + 1)
  return fl ~ /^[gpiI0-9]*$/
}
function sedok(k, i,   j, w, script) {
  script = 0
  for (j = i + 1; j <= CW[k]; j++) {
    w = W[k, j]
    if (w == "-n" || w == "-E" || w == "-r" || w == "--quiet") continue
    if (w == "-e") { j++; if (!sedscript(W[k, j])) return 0; script = 1; continue }
    if (w ~ /^-/) return 0
    if (!script) { if (!sedscript(w)) return 0; script = 1; continue }
  }
  return script
}
# git log/show/diff/grep: every option word must be on this list (exact, or a pattern below); plain words are
# revisions, pathspecs or option values. Abbreviated long options (--op= for --open-files-in-pager, --ext-dif) are
# not on it, so they keep the old verdict.
function gitreadopt(w) {
  if (w ~ /^-[nilEFwcvhHIqpsz]+$/) return 1
  if (w ~ /^-U[0-9]+$|^-[0-9]+$|^--max-count=[0-9]+$/) return 1
  if (w ~ /^--(oneline|stat|shortstat|numstat|name-only|name-status|patch|no-patch|no-color|cached|staged|all|reverse|graph|decorate|no-merges|first-parent|follow|abbrev-commit|word-diff|ignore-case|count|files-with-matches|line-number|fixed-strings|extended-regexp|word-regexp)$/) return 1
  if (w ~ /^--(format|pretty|grep|since|until|after|before|author|date)=/) return 1
  if (w == "--" || w == "-e" || w == "--grep" || w == "--author" || w == "--since" || w == "--until") return 1
  return 0
}
function gitcommitopt(w) {
  if (w == "-" || w ~ /^-[qmFasn]+$/) return 1
  if (w ~ /^--(message|file)=/) return 1
  return w ~ /^(--|--quiet|--allow-empty|--no-verify|--signoff|--all|--amend|--no-edit)$/
}
function toolok(k,   n, i, b, w, j, sub1, sudoed, gc) {
  n = CW[k]; i = 1; sudoed = 0
  while (i <= n && isassign(W[k, i])) { if (!okname(W[k, i])) return 0; i++ }
  if (i > n) return 1
  for (;;) {
    w = W[k, i]
    if (WD[k, i] || WQ[k, i]) return 0
    if (w == "sudo") { sudoed = 1; i++; while (i <= n && W[k, i] ~ /^-/) { if (W[k, i] == "-u") i += 2; else if (W[k, i] ~ /^-(n|E|H|k)$/) i++; else return 0 } continue }
    if (w == "env") { i++; while (i <= n && isassign(W[k, i])) { if (!okname(W[k, i])) return 0; i++ } if (i <= n && W[k, i] ~ /^-/) return 0; continue }
    if (w == "time") { i++; if (W[k, i] == "-p") i++; continue }
    if (w == "command") { i++; if (W[k, i] ~ /^-/) return 0; continue }
    break
  }
  if (i > n) return 0
  if (w ~ /\//) { if (w !~ /^(\/run\/current-system\/sw\/bin|\/usr\/bin|\/bin)\/[a-z]+$/) return 0; sub(/.*\//, "", w) }
  b = w
  # no tool below writes files through an option, except the ones checked here; a long --o* option keeps the old
  # verdict everywhere except journalctl (format names only)
  if (b != "journalctl" && b != "git") for (j = i + 1; j <= n; j++) if (W[k, j] ~ /^--o/) return 0
  if (b == "cd") { HASCD = 1; return 1 }
  if (b ~ /^(e|f)?grep$|^(cat|head|tail|wc|ls|jq|pgrep|cut|tr|readlink|basename|dirname|true|echo)$/) return 1
  if (b == "journalctl") {
    for (j = i + 1; j <= n; j++) {
      if (W[k, j] ~ /^--o[a-z-]*=/) { w = W[k, j]; sub(/^[^=]*=/, "", w); if (!jfmt(w)) return 0; continue }
      if (W[k, j] == "-o" || W[k, j] ~ /^--o/) { j++; if (!jfmt(W[k, j])) return 0; continue }
      if (W[k, j] ~ /^-o./) { if (!jfmt(substr(W[k, j], 3))) return 0 }
    }
    return 1
  }
  if (b == "uniq") { j = 0; for (i = i + 1; i <= n; i++) if (W[k, i] !~ /^-./) j++; return j <= 1 }
  if (b == "printf") { for (j = i + 1; j <= n; j++) if (W[k, j] ~ /^-v/) return 0; return 1 }
  if (b == "rg") { for (j = i + 1; j <= n; j++) if (W[k, j] ~ /^--(pr|fi|ho)/) return 0; return 1 }
  if (b == "sort") { for (j = i + 1; j <= n; j++) if (W[k, j] ~ /^-/ && W[k, j] !~ /^-[nrufhVsbdgiMRz]+$|^-[kt]/) return 0; return 1 }
  if (b == "sed") return sedok(k, i)
  if (b == "systemctl") { for (j = i + 1; j <= n; j++) { if (W[k, j] ~ /^-/) continue; return W[k, j] ~ /^(status|show|cat)$/ } return 0 }
  if (b == "git") {
    j = i + 1; gc = 0
    while (j <= n && W[k, j] ~ /^-/) { if (W[k, j] == "-C") { gc = 1; j += 2 } else if (W[k, j] == "--no-pager" || W[k, j] == "-P") j++; else return 0 }
    sub1 = W[k, j]
    if (sub1 == "commit") {
      if (gc || sudoed) return 0
      HASCOMMIT = 1
      for (i = j + 1; i <= n; i++) if (W[k, i] ~ /^-/ && !gitcommitopt(W[k, i])) return 0
      for (i = j + 1; i <= n; i++) if (W[k, i] ~ /^-[a-zA-Z]*[mF]|^--(message|file)=/) return 1
      return 0
    }
    if (sub1 !~ /^(log|show|diff|grep)$/) return 0
    for (i = j + 1; i <= n; i++) if (W[k, i] ~ /^-/ && !gitreadopt(W[k, i])) return 0
    return 1
  }
  return 0
}
function jfmt(v) { return v ~ /^(short|short-full|short-iso|short-iso-precise|short-precise|short-monotonic|short-unix|verbose|export|json|json-pretty|json-sse|json-seq|cat|with-unit)$/ }
{ CMD = (NR > 1) ? CMD "\n" $0 : $0 }
END {
  S = CMD; N = length(S); P = 1; CUR = newcmd()
  parse("")
  ok = !BAD
  for (k = 1; ok && k <= NCMAX; k++) if (CW[k] > 0 && !toolok(k)) ok = 0
  if (WRITES || (HASCD && HASCOMMIT)) ok = 0
  if (ok && MENT != cnt(S)) ok = 0
  print (ok ? "RELAX " : "KEEP ") length(CMD)
}'

LEN=$(printf '%s' "$COMMAND" | LC_ALL=C wc -c 2>/dev/null)
VERDICT=""
if [ "$LEN" -le 204800 ] 2>/dev/null && command -v gawk >/dev/null 2>&1; then
  VERDICT=$(printf '%s' "$COMMAND" | LC_ALL=C timeout 3 gawk "$AWK_PROG" 2>/dev/null)
fi
[ "$VERDICT" = "RELAX $LEN" ] && exit 0
deny
