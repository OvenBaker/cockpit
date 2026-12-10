#!/usr/bin/env bash
# Real isolated tmux; fake Claude. No production panes, credentials or model calls.
set -euo pipefail
CK=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
T=$(mktemp -d /tmp/ck-profile.XXXXXX); socket="ck-profile-$$"
trap 'tmux -L "$socket" kill-server 2>/dev/null || true; rm -rf "$T"' EXIT
mkdir -p "$T/accounts" "$T/beta" "$T/bin" "$T/work" "$T/.claude/projects"
printf '%s\n' "$T/beta" > "$T/accounts/work2.configdir"
printf '%s\n' '{"claudeAiOauth":{"accessToken":"fixture-only"}}' > "$T/beta/.credentials.json"
cat > "$T/bin/claude" <<'EOF'
#!/usr/bin/env bash
python3 -c 'import os,json; print(json.dumps({k:os.getenv(k) for k in ["CLAUDE_CONFIG_DIR","CLAUDE_CODE_OAUTH_TOKEN"]}))' >> "$PROFILE_RESULT"
# A resumed session behaves as Claude Code was measured to (2.1.341): it registers itself, deletes that record
# the moment it is hung up, and only then writes the end of its transcript, creating the file if it is gone.
# So a move that trusts the record leaves a second copy of the session behind.
sid=""; prev=""; for a in "$@"; do [[ "$prev" == --resume ]] && sid="$a"; prev="$a"; done
if [[ -n "$sid" ]]; then
  root="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"; mkdir -p "$root/sessions"
  printf '{"pid":%d,"sessionId":"%s","procStart":"%s"}\n' $$ "$sid" "$(awk '{print $22}' /proc/$$/stat)" > "$root/sessions/$$.json"
  transcript="$(compgen -G "$root/projects/*/$sid.jsonl")"
  trap 'rm -f "$root/sessions/$$.json"; sleep 2; mkdir -p "${transcript%/*}"; echo "{\"shutdown\":$$}" >> "$transcript"; exit 0' HUP
fi
sleep 60 & wait $!
EOF
chmod +x "$T/bin/claude"
printf 'export PATH=%q/bin:$PATH\n' "$T" > "$T/.bash_profile"
E=(env HOME="$T" PATH="$T/bin:$PATH" COCKPIT_ACCOUNTS_DIR="$T/accounts" COCKPIT_TMUX="tmux -L $socket" COCKPIT_SESSION=profile COCKPIT_NO_SINGLETON=1 COCKPIT_LAYOUT_DB="$T/layout.db" SANTA_DB="$T/santa.db" COCKPIT_CODEX_REMOTE=0 PROFILE_RESULT="$T/results")
"${E[@]}" tmux -L "$socket" new-session -d -s profile 'sleep 60'
# Simulate inherited stale auth in tmux; explicit primary launches must remove it.
tmux -L "$socket" set-environment -t profile CLAUDE_CONFIG_DIR "$T/beta"
tmux -L "$socket" set-environment -t profile CLAUDE_CODE_OAUTH_TOKEN wrong-account
"${E[@]}" "$CK/cockpit-spawn" --cwd "$T/work" --account work2 >/dev/null
"${E[@]}" "$CK/cockpit-spawn" --cwd "$T/work" >/dev/null
for i in $(seq 1 50); do [[ -f "$T/results" && $(wc -l < "$T/results") -eq 2 ]] && break; sleep 0.1; done
python3 - "$T" <<'PY'
import pathlib,json,sys
p=pathlib.Path(sys.argv[1]);rows=[json.loads(x) for x in (p/'results').read_text().splitlines()]
assert len(rows)==2,rows
assert {'CLAUDE_CONFIG_DIR':str(p/'beta'),'CLAUDE_CODE_OAUTH_TOKEN':None} in rows,rows
assert {'CLAUDE_CONFIG_DIR':None,'CLAUDE_CODE_OAUTH_TOKEN':None} in rows,rows
print('PASS: Beta directory reaches child; primary removes inherited Beta directory and token')
PY

# Switching a pane's account moves its session: restart keeps a Beta session in Beta's folder; switching the
# pane to default waits for the old process to finish writing, moves the session's files into ~/.claude and
# resumes it there.
sid=abcdef12-0000-0000-0000-000000000001
enc="$T/work"; enc="${enc//\//-}"; enc="${enc//./-}"
mkdir -p "$T/beta/projects/$enc" "$T/beta/file-history/$sid"
printf '{"type":"system","cwd":"%s","sessionId":"%s"}\n' "$T/work" "$sid" > "$T/beta/projects/$enc/$sid.jsonl"
echo edit > "$T/beta/file-history/$sid/edit@v1"
pane=$("${E[@]}" "$CK/cockpit-spawn" --cwd "$T/work" --account work2)
tmux -L "$socket" set -p -t "$pane" @session_id "$sid"
"${E[@]}" "$CK/cockpit-restart" "$pane" >/dev/null
for i in $(seq 1 50); do compgen -G "$T/beta/sessions/*.json" >/dev/null && break; sleep 0.1; done
[[ -f "$T/beta/projects/$enc/$sid.jsonl" ]] || { echo "FAIL: restart moved the session"; exit 1; }
"${E[@]}" "$CK/cockpit-account" "$pane" default
for i in $(seq 1 100); do [[ $(wc -l < "$T/results") -ge 5 ]] && break; sleep 0.1; done
python3 - "$T" "$sid" "$enc" <<'PY2'
import pathlib,json,sys
p,sid,enc=pathlib.Path(sys.argv[1]),sys.argv[2],sys.argv[3]
rows=[json.loads(x) for x in (p/'results').read_text().splitlines()]
assert len(rows)==5,rows
assert rows[3]=={'CLAUDE_CONFIG_DIR':str(p/'beta'),'CLAUDE_CODE_OAUTH_TOKEN':None},rows[3]
assert rows[4]=={'CLAUDE_CONFIG_DIR':None,'CLAUDE_CODE_OAUTH_TOKEN':None},rows[4]
moved=p/'.claude/projects'/enc/f'{sid}.jsonl'
assert moved.is_file() and not (p/'beta/projects'/enc/f'{sid}.jsonl').exists()
assert 'shutdown' in moved.read_text(),moved.read_text()
assert (p/'.claude/file-history'/sid/'edit@v1').is_file() and not (p/'beta/file-history'/sid).exists()
print('PASS: switching to default waits for the old process, moves the session into ~/.claude and resumes it there')
PY2

# A session with a transcript in both folders is refused, and the pane says which files, not "account \"\"".
mkdir -p "$T/beta/projects/$enc"; echo '{}' > "$T/beta/projects/$enc/$sid.jsonl"
reason=$("${E[@]}" bash -c 'source "$1/lib.sh"; cockpit_account_reason "" "$2"' _ "$CK" "$sid" || true)
shown=$("${E[@]}" bash -c 'source "$1/lib.sh"; cmd=$(cockpit_account_refuse_cmd "" "$2"); bash -c "${cmd%%; rc=*}"' _ "$CK" "$reason" || true)
[[ "$shown" == *'account "default"'* && "$shown" == *"$T/beta/projects/$enc/$sid.jsonl"* && "$shown" == *cockpit-restart* ]] \
  || { echo "FAIL: duplicate refusal does not explain itself: $shown"; exit 1; }
echo 'PASS: a duplicated session is refused with the files named'
