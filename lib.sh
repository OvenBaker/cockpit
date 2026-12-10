# cockpit/lib.sh — shared helpers. Source this; don't execute.
# Three concerns: (1) pick sessions from santa's DB, (2) map a session
# to its live JSONL transcript, (3) classify that transcript's current state.

PROFILE_ENV=(); PROFILE_UNSET=(); PROFILE_LEGACY_AUTH=0
COCKPIT_PROFILE_TOOL="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/claude-profile"
SANTA_DB="${SANTA_DB:-$HOME/.local/share/santa/index.db}"
PROJECTS_DIR="${PROJECTS_DIR:-$HOME/.claude/projects}"
CODEX_SESSIONS="${CODEX_SESSIONS:-$HOME/.codex/sessions}"   # Codex rollout store
AGY_HOME="${AGY_HOME:-$HOME/.gemini/antigravity-cli}"       # Antigravity (agy) state: history.jsonl, conversations/<id>.db
COCKPIT_SESSION="${COCKPIT_SESSION:-cockpit}"
# Pane arrangement. even-horizontal = tall side-by-side columns (best on wide
# monitors); tiled = grid; even-vertical = stacked rows. Override via env.
COCKPIT_LAYOUT="${COCKPIT_LAYOUT:-even-horizontal}"
# Solo-pane width. A workspace holding a single pane is shrunk to this percent of
# the terminal (tmux draws the window top-left and leaves the rest blank) so a lone
# agent doesn't sprawl across an ultra-wide. Snaps back to full width the moment a
# second pane arrives. 0/empty disables; never narrower than COCKPIT_SOLO_MIN cols
# (below that the terminal is small enough that full width is the right answer).
COCKPIT_SOLO_WIDTH="${COCKPIT_SOLO_WIDTH:-50}"
COCKPIT_SOLO_MIN="${COCKPIT_SOLO_MIN:-120}"

# Remote Control: launch claude panes with `--remote-control` so they can be
# driven from the Claude app (claude.ai / mobile) — the whole point of steering
# cockpit away from the desk. On by default; set COCKPIT_REMOTE_CONTROL=0 for
# plain interactive Claude panes. Codex uses a shared app-server instead (below).
COCKPIT_REMOTE_CONTROL="${COCKPIT_REMOTE_CONTROL:-1}"

# The Windows app and terminal panes attach to the same WSL backend. An explicit
# opt-out restores standalone Codex without affecting Claude remote control.
COCKPIT_CODEX_REMOTE="${COCKPIT_CODEX_REMOTE:-1}"
COCKPIT_CODEX_REMOTE_URL="${COCKPIT_CODEX_REMOTE_URL:-ws://127.0.0.1:43129}"

# --- shared picker ----------------------------------------------------------
# cockpit-select renders a filterable list and returns the chosen row; it makes no tmux calls, so
# the caller keeps the single mutation for its action. Resolved beside the scripts first — a
# pinned deploy dir carries its own copy, so a deploy stays self-contained instead of drifting
# against whatever happens to be on PATH — then PATH. COCKPIT_SELECT overrides both.
COCKPIT_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ck_select_bin() {
  local b="${COCKPIT_SELECT:-$COCKPIT_LIB_DIR/cockpit-select}"
  [[ -x "$b" ]] || b=$(command -v cockpit-select 2>/dev/null || true)
  [[ -n "$b" ]] || return 1
  printf '%s\n' "$b"
}

# ck_select <title> [args…] — rows on stdin, the chosen row on stdout.
# Exit 1 = cancelled (caller should abort without mutating), 2 = picker missing.
ck_select() {
  local title="$1"; shift
  local bin; bin=$(ck_select_bin) || {
    printf '  cockpit-select not found on PATH or in %s\n' "$COCKPIT_LIB_DIR" >/dev/tty
    printf '  build it:  go build -o ~/.local/bin/cockpit-select ./cmd/cockpit-select\n' >/dev/tty
    read -rsn1 -p "  (any key to close) " </dev/tty || true
    return 2; }
  "$bin" --title "$title" "$@"
}

# Emit the ` --remote-control <name>` fragment for a claude launch — leading
# space, empty string when RC is off. <name> is what the Claude app shows in its
# session list; defaults to the cwd basename (trimmed) when a caller has no nicer
# label. %q-quoted so it survives intact through the `bash -lc "$(printf %q …)"`
# wrapper every launcher builds around the resume/spawn command (one unquote by
# that inner bash restores the literal name — same proven path as `cd %q`).
cockpit_rc_args() {
  [[ "${COCKPIT_REMOTE_CONTROL:-1}" == 1 && "${PROFILE_LEGACY_AUTH:-0}" == 0 ]] || return 0
  local name="${1:-}" cwd="${2:-}"
  [[ -n "$name" ]] || name=$(basename "${cwd:-$HOME}")
  printf ' --remote-control %q' "${name:0:48}"
}

# Cockpit's Codex permission posture. Cockpit sessions deliberately run without
# the Linux/WSL bwrap sandbox, while keeping on-request approvals routed through
# Codex's automatic reviewer. Remote TUI resumes reject permission flags, so
# that mode gets these defaults from cockpit-codex-server instead.
cockpit_codex_launch_argv() {
  local cwd="${1:-$PWD}" orb="${2:-}"
  # The remote TUI does not forward arbitrary per-invocation config. Keep orb
  # sessions local until that channel and its developer instructions can be
  # provisioned through a supported remote API path.
  if [[ "$COCKPIT_CODEX_REMOTE" == 1 && -z "$orb" ]]; then
    printf '%s\n' --remote "$COCKPIT_CODEX_REMOTE_URL" --cd "$cwd"
  else
    if [[ "$COCKPIT_CODEX_REMOTE" == 1 && -n "$orb" ]]; then
      echo 'cockpit: using standalone Codex to preserve per-session orb configuration' >&2
    fi
    printf '%s\n' \
      --sandbox danger-full-access \
      --ask-for-approval on-request \
      -c approvals_reviewer=auto_review
  fi
}

# Check before replacing a live pane. Never silently fall back to an independent
# backend: it would appear healthy locally while disappearing from mobile.
cockpit_codex_backend_ready() {
  [[ "$COCKPIT_CODEX_REMOTE" == 1 ]] || return 0
  [[ -z "${1:-}" ]] || return 0  # orb-bound sessions use standalone mode
  curl --fail --silent --connect-timeout 1 --max-time 3 \
    "${COCKPIT_CODEX_REMOTE_URL/ws/http}/readyz" >/dev/null && return 0
  echo "Codex backend unavailable at $COCKPIT_CODEX_REMOTE_URL; start cockpit-codex-server.service or set COCKPIT_CODEX_REMOTE=0 for standalone mode" >&2
  return 1
}

# The same argv, %q-quoted for launchers that cross one bash -lc hop.
cockpit_codex_launch_args() {
  local arg
  while IFS= read -r arg; do printf ' %q' "$arg"; done < <(cockpit_codex_launch_argv "$@")
}

# ── per-pane Claude account ────────────────────────────────────────────────
# Named accounts can register an isolated login via accounts/<name>.configdir.
# Legacy mixed-root sessions retain private <name>.token authentication until
# deliberately migrated. New sessions use the isolated root. Missing login or
# invalid credentials refuse launch; never fall back to the primary account.
COCKPIT_ACCOUNTS_DIR="${COCKPIT_ACCOUNTS_DIR:-$HOME/.config/cockpit/accounts}"

# The account NAME becomes a tmux option value, a filename component and a JSON field, so it is deliberately
# narrow: it can never be a path traversal, an option-parsing surprise or a control character.
cockpit_account_name_ok() { [[ "${1:-}" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,31}$ ]]; }

# A pane @role is free-text-adjacent tmux option value, so it stays as narrow as the account name: lowercase
# only (it also lands in the pane-border-format, where case noise is a distraction, not information).
cockpit_role_ok() { [[ "${1:-}" =~ ^[a-z0-9_-]+$ ]]; }

# ── per-launch model / reasoning effort (cockpit-spawn --model/--effort) ───────────────────────────────────
# Both are OPTIONAL and both are validated narrowly because they land in a provider argv (and, for the
# seeded path, a durable record). Absent → nothing is appended and the launch is byte-identical to before.
cockpit_model_ok()  { [[ "${1:-}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$ ]]; }
# $2 = provider; agy alone also accepts `max`, so Claude's and Codex's lists are not widened.
cockpit_effort_ok() {
  [[ "${1:-}" =~ ^(low|medium|high|xhigh)$ ]] && return 0
  [[ "${2:-}" == agy && "${1:-}" == max ]]
}
# One argv element per line, in the shape each provider takes: codex `-m ID` / `-c model_reasoning_effort="L"`,
# claude `--model ID` / `--effort L`. Empty model / effort contribute nothing. $1 provider, $2 model, $3 effort.
cockpit_model_argv() {
  local provider="${1:-}" model="${2:-}" effort="${3:-}"
  if [[ "$provider" == codex ]]; then
    [[ -z "$model" ]]  || printf '%s\n' -m "$model"
    [[ -z "$effort" ]] || printf '%s\n' -c "model_reasoning_effort=\"$effort\""
  else   # claude and agy share --model / --effort
    [[ -z "$model" ]]  || printf '%s\n' --model "$model"
    [[ -z "$effort" ]] || printf '%s\n' --effort "$effort"
  fi
}
# The same argv as ` %q`-quoted words for the shell-string launch paths (cockpit-spawn's non-seeded launch).
cockpit_model_args() {
  local arg
  while IFS= read -r arg; do printf ' %q' "$arg"; done < <(cockpit_model_argv "$@")
}

cockpit_account_token_path() { printf '%s/%s.token' "${COCKPIT_ACCOUNTS_DIR:-$HOME/.config/cockpit/accounts}" "$1"; }

# The header mark for a bound account (a single Greek letter, typically) — purely cosmetic, so it is
# DERIVED here, never persisted: @account is the durable identity, and the mark is recomputed wherever
# @account is stamped, from ${COCKPIT_ACCOUNTS_DIR}/<name>.mark (one trimmed line). An unrecognized name,
# a missing mark file, or an empty one all resolve the same way — no mark — never an error: this is
# decoration, not a binding, and must never be why a spawn or restore refuses.
#
# Letter convention (assigned by hand in each account's .mark file, not derived here): α is reserved for
# the DEFAULT/primary account, which carries no @account option at all and therefore never resolves through
# THIS function (it has no name to look up) — see cockpit_default_account_mark for its own mark. Named
# accounts start at β and continue γ, δ, … in the order they're introduced.
cockpit_account_mark() {
  local name="${1:-}" path="" mark=""
  cockpit_account_name_ok "$name" || { printf ''; return 0; }
  path="${COCKPIT_ACCOUNTS_DIR:-$HOME/.config/cockpit/accounts}/$name.mark"
  # `read` trims surrounding IFS whitespace for us. Its exit status is NOT gated on: a mark file with no
  # trailing newline (the common `printf 'α' > file` shape) still reads correctly but reports EOF, which
  # would otherwise be misread as "no mark".
  [[ -f "$path" ]] && read -r mark < "$path" 2>/dev/null
  printf '%s' "$mark"
}

# The DEFAULT/primary account's own mark — it has no NAME to pass to cockpit_account_mark, so it is looked
# up separately at ${COCKPIT_ACCOUNTS_DIR}/default.mark (same one-trimmed-line semantics). α unless that
# file exists and says otherwise — an operator can blank it (empty file → no mark on default-account panes)
# or repoint it, without touching code.
cockpit_default_account_mark() {
  local path="${COCKPIT_ACCOUNTS_DIR:-$HOME/.config/cockpit/accounts}/default.mark" mark='α'
  [[ -f "$path" ]] || { printf '%s' "$mark"; return 0; }
  mark=""
  read -r mark < "$path" 2>/dev/null
  printf '%s' "$mark"
}

# What @account_mark should be stamped as for a given (account NAME, agent) pair — the single place that
# folds the "unmarked default account still gets a mark" rule in, so all 6 stamp sites call one function
# instead of repeating this conditional. A bound NAMED account uses its own mark (possibly "" — the header
# then falls back to "· name"). No bound account on a CLAUDE pane uses the default mark. Anything else
# (no account, non-Claude agent — accounts are a Claude-only concept) gets no mark at all.
cockpit_pane_account_mark() {
  local acct="${1:-}" agent="${2:-}" mark
  mark=$(cockpit_account_mark "$acct")
  if [[ -z "$mark" && -z "$acct" && "$agent" == claude ]]; then
    mark=$(cockpit_default_account_mark)
  fi
  printf '%s' "$mark"
}

# Compact "what account" text for LISTING surfaces (cockpit-pick's dormant-session rows, `cockpit --list`)
# where there is no live pane to attach a tmux format fragment to — the same rule the header uses, just
# as one plain string: the mark if one exists, else "·name" so an unmarked bound account is still visible,
# else "" for no binding (including every non-claude agent, since accounts are Claude-only).
cockpit_pane_account_display() {
  local acct="${1:-}" agent="${2:-}" mark
  mark=$(cockpit_pane_account_mark "$acct" "$agent")
  if [[ -n "$mark" ]]; then printf '%s' "$mark"
  elif [[ -n "$acct" ]]; then printf '·%s' "$acct"
  else printf ''; fi
}

# Resolve an account to its token. SUCCESS: the token alone on stdout, rc 0.
# FAILURE: nothing on stdout, one human-readable line on stderr, rc 1.
# Callers that need the reason as a VALUE (the restore path bakes it into the pane) capture stderr:
#   reason=$(cockpit_account_token "$n" 2>&1 >/dev/null)
cockpit_account_token() {
  local name="${1:-}" path mode token
  [[ -n "$name" ]] || { echo "account name is empty" >&2; return 1; }
  cockpit_account_name_ok "$name" \
    || { echo "account name '$name' is not [A-Za-z0-9][A-Za-z0-9_-]{0,31}" >&2; return 1; }
  path=$(cockpit_account_token_path "$name")
  # A symlink is refused outright: its own mode is meaningless (symlinks are 0777), so the credential mode
  # check below would be reading the wrong inode's permissions. Same leaf discipline as the seed state dir.
  [[ -L "$path" ]] && { echo "token file $path is a symlink" >&2; return 1; }
  [[ -e "$path" ]] || { echo "no token file at $path (mint one: claude setup-token)" >&2; return 1; }
  [[ -f "$path" ]] || { echo "token file $path is not a regular file" >&2; return 1; }
  [[ -r "$path" ]] || { echo "token file $path is not readable" >&2; return 1; }
  # It is a credential: any group or other bit at all refuses. 0600 (or 0400) is the only shape accepted.
  mode=$(stat -c '%a' "$path" 2>/dev/null) || { echo "cannot stat token file $path" >&2; return 1; }
  [[ "$mode" =~ ^[0-7]{3,4}$ ]] || { echo "cannot read mode of token file $path" >&2; return 1; }
  (( (8#$mode & 077) == 0 )) \
    || { echo "token file $path is mode $mode — group/other accessible; chmod 600 it" >&2; return 1; }
  token=$(cat -- "$path" 2>/dev/null) || { echo "cannot read token file $path" >&2; return 1; }
  token="${token#"${token%%[![:space:]]*}"}"; token="${token%"${token##*[![:space:]]}"}"   # trim both ends
  # THE hazard (fact 2 above): an empty token is treated as UNSET by Claude Code, so a pane bound to a second
  # account would run silently on the FIRST one. Refuse rather than ever pass it through.
  [[ -n "$token" ]] \
    || { echo "token file $path is empty (an empty CLAUDE_CODE_OAUTH_TOKEN is read as UNSET — it would silently run on the primary account)" >&2; return 1; }
  # A real setup-token value is one opaque whitespace-free word. Anything else is a mangled paste, and it is
  # also the only value here capable of confusing a VAR=VALUE env assignment.
  case "$token" in *[[:space:]]*|*[[:cntrl:]]*)
    echo "token file $path does not contain a single whitespace-free token" >&2; return 1;; esac
  printf '%s' "$token"
}

# Resolve account authentication and transcript root together before touching a pane.
# PROFILE_ENV is a tmux -e argv array; no credentials enter persistent pane metadata.
# A non-empty $3 resolves the account's own root even when the session's files are elsewhere: the caller is
# about to move them there (cockpit_respawn_resume with its move argument).
cockpit_profile_env() {
  local account="${1:-default}" sid="${2:-}" move="${3:-}" output line
  [[ -n "$account" ]] || account=default
  if [[ "$account" != default ]]; then
    cockpit_account_name_ok "$account" || { echo "account name '$account' is not [A-Za-z0-9][A-Za-z0-9_-]{0,31}" >&2; return 1; }
    if [[ ! -f "$COCKPIT_ACCOUNTS_DIR/$account.configdir" ]]; then
      cockpit_account_token "$account" >/dev/null || return 1
    fi
  fi
  output=$("$COCKPIT_PROFILE_TOOL" --account "$account" --session "$sid" ${move:+--move} env) || return 1
  PROFILE_ENV=(); PROFILE_UNSET=(); PROFILE_LEGACY_AUTH=0
  while IFS= read -r line; do
    if [[ "$line" == *=* ]]; then PROFILE_ENV+=(-e "$line"); else PROFILE_UNSET+=("$line"); fi
    [[ "$line" == CLAUDE_CODE_OAUTH_TOKEN=* ]] && PROFILE_LEGACY_AUTH=1
  done <<< "$output"
  return 0
}
# tmux -e NAME does not clear a value inherited from the session environment.
# Clear absent profile variables inside the login shell, immediately before exec.
cockpit_profile_command() {
  local command="$1" agent="${2:-claude}" name
  if [[ "$agent" == claude && ${#PROFILE_UNSET[@]} -gt 0 ]]; then
    printf 'unset'
    for name in "${PROFILE_UNSET[@]}"; do printf ' %q' "$name"; done
    printf '; '
  fi
  printf '%s' "$command"
}

# With a session id as $2, also checks that THIS session can resume there — the account can be fine while the
# session is not (files in another account's folder, or in two).
cockpit_account_check() {
  local name="${1:-default}" sid="${2:-}"
  if [[ "$name" != default && ! -f "$COCKPIT_ACCOUNTS_DIR/$name.configdir" ]]; then
    cockpit_account_token "$name" >/dev/null || return 1
    [[ -n "$sid" ]] || return 0
  fi
  "$COCKPIT_PROFILE_TOOL" --account "$name" --session "$sid" check
}
# The poller resolves every pane's transcript, and each lookup asked claude-profile (a ~60 ms Python start) for
# the account roots: with ~60 Claude panes that was most of a CPU core on a two-second cycle. A long-running
# caller sets _CK_ROOTS from one call and refreshes it on its own slow timer; everyone else runs it live.
_CK_ROOTS=""
cockpit_project_roots() {
  [[ -n "$_CK_ROOTS" ]] && { printf '%s\n' "$_CK_ROOTS"; return 0; }
  printf '%s\n' "$PROJECTS_DIR"
  # Explicit PROJECTS_DIR overrides remain isolated (including scratch-server tests).
  [[ "$PROJECTS_DIR" == "$HOME/.claude/projects" ]] || return 0
  local name root
  while IFS=$'\t' read -r name root; do
    [[ "$name" != default ]] && printf '%s/projects\n' "$root"
  done < <("$COCKPIT_PROFILE_TOOL" roots)
}

# The refusal reason alone, as a VALUE, for callers that must prefix it or show it inside a pane rather than
# let it land on their own stderr. Prints nothing and returns 1 when the account (and session, if given)
# actually resolves.
cockpit_account_reason() { cockpit_account_check "$@" >/dev/null 2>&1 && return 1; cockpit_account_check "$@" 2>&1 >/dev/null; }

# Every account that currently RESOLVES, one name per line, sorted. Only valid ones are listed: an entry the
# operator cannot actually launch on is worse than no entry, because the chooser would offer a key that then
# refuses. `cockpit_accounts_broken` names the rest, so a mistyped or mis-chmodded token file is visible
# rather than mysteriously absent.
cockpit_accounts_list() {
  local f name
  for f in "${COCKPIT_ACCOUNTS_DIR:-$HOME/.config/cockpit/accounts}"/*.{token,configdir}; do
    [[ -e "$f" ]] || continue
    name=${f##*/}; name=${name%.*}
    cockpit_account_check "$name" >/dev/null 2>&1 && printf '%s\n' "$name"
  done | sort -u
}

cockpit_accounts_broken() {
  local f name
  for f in "${COCKPIT_ACCOUNTS_DIR:-$HOME/.config/cockpit/accounts}"/*.{token,configdir}; do
    [[ -e "$f" ]] || continue
    name=${f##*/}; name=${name%.*}
    cockpit_account_check "$name" >/dev/null 2>&1 || printf '%s\t%s\n' "$name" "$(cockpit_account_check "$name" 2>&1 >/dev/null)"
  done | sort -u
}

# An inner pane command that REFUSES visibly instead of starting on the default account. Restore uses this
# when a pane's @account no longer resolves: silently falling back would bill the subscription the binding
# exists to protect, and nothing on screen would say so. Wrapped in cockpit_keep_pane_on_failure so the pane
# (and therefore the workspace, and therefore the layout row) survives to be read and fixed.
cockpit_account_refuse_cmd() {   # account-name  reason → inner command
  local name="${1:-default}" reason="$2" msg why=""
  [[ "$name" == default ]] || why=$'Not falling back to the default account: that would bill the wrong subscription.\n'
  # The blank lines are for tmux: a restore prints this while panes are still being resized, and every line
  # that comes to wrap pushes one row off the top — which would be the headline.
  printf -v msg '\n\n\n\n\033[31mcockpit: not started on Claude account "%s":\033[0m\n  %s\n%sOnce fixed, resume it here: %s/cockpit-restart $TMUX_PANE\n' \
    "$name" "$reason" "$why" "$(dirname "${COCKPIT_PROFILE_TOOL/#$HOME/\~}")"
  # `(exit 78)` and NOT a bare `exit 78`: a bare exit ends the `bash -lc` shell right there, so the keep-pane
  # wrapper appended after it never runs and tmux closes the pane — taking the workspace with it when it was
  # the last one. The subshell sets $? without leaving the shell, which is what the wrapper reads.
  cockpit_keep_pane_on_failure "printf %s $(printf %q "$msg"); (exit 78)"
}

# ── brief-studio launch posture (Orbital's `orb` MCP channel) ───────────────────────────────────────────────
# A brief-studio pane is a workshop session Orbital launched to develop a brief. Three things make it usable
# from Orbital and NOTHING else about the spawn contract changes:
#   1. provider STARTUP trust gates are suppressed — folder trust and new-MCP-server confirmation carry no
#      decision worth the operator's attention and block a seeded launch before any work begins;
#   2. the appended system text tells the worker to ask through `orb_ask` and end its turn;
#   3. the `orb` MCP server is provisioned into the session so it HAS that tool.
# All three are strictly PER INVOCATION: no user-level provider settings file is read or written, so nothing
# here follows the operator into his own sessions and nothing goes stale when a repository moves.

# The brief-studio system text. The brief is being AUTHORED here, so this deliberately carries none of the
# agent profile's three wrong clauses: no scope ceiling, no agent counterpart, no assume-and-proceed.
COCKPIT_BRIEF_STUDIO_SYSTEM_TEXT='You are developing a brief in the build-a-brief workshop. The brief is being AUTHORED here, not consumed: it is not complete and it is not a scope ceiling. Your counterpart is the operator, a person, reached in this terminal or through Orbital — never another agent. The loop exists to resolve ambiguity WITH him, so when a genuine ambiguity blocks good work do not state an assumption and proceed. Instead call the orb_ask tool: the question in plain text, and where a real choice exists 2 or 3 candidate readings, each with the consequence of taking it. Then END YOUR TURN immediately. orb_ask registers the question and returns a questionId at once. It never blocks, so do not wait on it, do not poll it, and do not hold any tool call open waiting for an answer. When the operator answers, your pane is woken with a notice naming that questionId; call orb_fetch once with it to collect his prose and his selected reading, then carry on. Do not use option menus and do not enter plan mode. Ingest the intake/ notes in the brief directory before asking a question or finishing a loop pass.'

# Read and validate an orb server specification file: {"command": "<abs>", "args": [...], "env": {...}}.
# Echoes the compact JSON on success; on failure prints nothing and returns 1, so every caller can refuse the
# launch LOUDLY naming the missing server rather than spawning a session that cannot ask anything.
cockpit_orb_read_spec() {
  local file="$1" json
  [[ "$file" == /* && ! -L "$file" && -f "$file" ]] || return 1
  json=$(jq -c '
    if (.command|type)!="string" or ((.command|startswith("/"))|not) then error("command")
    elif ((.args // []) | type)!="array" or ((.args // []) | length) > 16 then error("args")
    elif ((.args // []) | map(select(type!="string")) | length) > 0 then error("args")
    elif ((.env // {}) | type)!="object" or ((.env // {}) | length) > 16 then error("env")
    elif ((.env // {}) | to_entries | map(select((.key|test("^[A-Za-z_][A-Za-z0-9_]*$")|not) or (.value|type)!="string")) | length) > 0 then error("env")
    else {command: .command, args: (.args // []), env: (.env // {})} end' -- "$file" 2>/dev/null) || return 1
  [[ -x "$(jq -r .command <<<"$json")" ]] || return 1
  printf '%s' "$json"
}

# The ONE Codex trust override, as a raw `-c` VALUE (no shell quoting). Trust is asserted from the launch cwd
# AT INVOCATION TIME rather than persisted into ~/.codex/config.toml: Codex does NOT inherit trust from a parent
# entry (operator-verified), and a persisted absolute path would silently stall every Codex session the moment
# the repo moves. A cwd that cannot be expressed as a TOML basic key is refused, never quietly dropped.
# Callers that cross a shell hop quote the result themselves; a real-argv caller uses it verbatim.
cockpit_codex_trust_value() {
  local cwd="$1"
  case "$cwd" in *'"'*|*'\'*|*$'\n'*|*$'\t'*|*$'\r'*) return 1;; esac
  printf 'projects."%s".trust_level="trusted"' "$cwd"
}

# Codex per-invocation config VALUES for a brief-studio launch, one TOML assignment per line. JSON string
# escaping is also valid for TOML basic strings over this input charset. Keeping raw values here lets the plain
# spawn quote them for its one shell hop while cockpit-seed-exec passes them as a real argv array.
cockpit_codex_brief_studio_values() {
  local cwd="$1" orb="$2" value trust instructions
  trust=$(cockpit_codex_trust_value "$cwd") || return 1
  [[ -n "$orb" ]] || return 1
  printf '%s\n' "$trust"
  printf 'mcp_servers.orb.command=%s\n' "$(jq -r '.command|@json' <<<"$orb")"
  printf 'mcp_servers.orb.args=%s\n' "$(jq -c '.args' <<<"$orb")"
  # A TOML inline table of bare keys. The env values are our own paths and tokens, and jq's @json escaping is
  # exactly TOML basic-string escaping over that charset.
  value=$(jq -r '.env | to_entries | map(.key + "=" + (.value|@json)) | join(",")' <<<"$orb")
  printf 'mcp_servers.orb.env={%s}\n' "$value"
  # A valid spec is not enough: a brief session without its question channel must fail startup rather than
  # silently continue. Codex owns the runtime initialization verdict; `required` makes that verdict fatal.
  printf 'mcp_servers.orb.required=true\n'
  instructions=$(jq -rn --arg value "$COCKPIT_BRIEF_STUDIO_SYSTEM_TEXT" '$value|@json')
  printf 'developer_instructions=%s\n' "$instructions"
}

# ── execution launch posture (Orbital's `orb` channel on a WORK session) ───────────────────────────────────
# An `execution` pane is a piece of work Orbital launched, not a workshop authoring a brief. It gets the orb
# channel and NOTHING else: no permission-mode change, no tool removal, no appended system text. brief-studio
# is deliberately not reused — its bypassPermissions would silently escalate an execution, and its workshop
# instructions would tell a work session it is authoring a brief.
#
# What the session is told about the channel is Orbital's own launch prompt's job, not this profile's: the
# profile stays text-free so it cannot misdescribe the work it carries.
#
# Codex per-invocation config VALUES for an execution launch, one TOML assignment per line: the startup trust
# override (a pane sitting on a folder-trust dialog is a session nobody can answer) and the orb server. No
# developer_instructions — that is the line between this profile and brief-studio.
cockpit_codex_execution_values() {
  local cwd="$1" orb="$2" value trust
  trust=$(cockpit_codex_trust_value "$cwd") || return 1
  [[ -n "$orb" ]] || return 1
  printf '%s\n' "$trust"
  printf 'mcp_servers.orb.command=%s\n' "$(jq -r '.command|@json' <<<"$orb")"
  printf 'mcp_servers.orb.args=%s\n' "$(jq -c '.args' <<<"$orb")"
  value=$(jq -r '.env | to_entries | map(.key + "=" + (.value|@json)) | join(",")' <<<"$orb")
  printf 'mcp_servers.orb.env={%s}\n' "$value"
  # An execution launched to ask through orb, without orb, goes quiet on the operator with no way to say why.
  printf 'mcp_servers.orb.required=true\n'
}

# The same values, %q-quoted for the one `bash -lc` hop used by a plain Codex spawn.
cockpit_codex_brief_studio_args() {
  local values value
  values=$(cockpit_codex_brief_studio_values "$1" "$2") || return 1
  while IFS= read -r value; do printf ' -c %q' "$value"; done <<<"$values"
}

# Labels come from arbitrary user text (santa's first_user_text = a session's
# first prompt), which routinely contains newlines and tabs. Stored raw in
# @label those break two things: the single-line pane border, and — worse — the
# TAB-separated layout snapshot, where one embedded newline splits a pane across
# several physical rows. On restore that yields a row with an empty workspace
# name, and `NAMEWIN[""]` is a "bad array subscript" crash. Collapse every
# whitespace run to one space and trim, so a stored @label is always one clean
# line. Call this at EVERY @label setter.
ck_clean_label() {
  local s="$1"
  s="${s//$'\t'/ }"; s="${s//$'\r'/ }"; s="${s//$'\n'/ }"
  while [[ "$s" == *"  "* ]]; do s="${s//  / }"; done   # squeeze (≤80 chars, cheap)
  s="${s#"${s%%[![:space:]]*}"}"; s="${s%"${s##*[![:space:]]}"}"   # trim ends
  printf '%s' "$s"
}

# Print a layout snapshot to stdout: an @active line naming the current
# workspace, then one window-grouped record per pane. <nil> placeholders keep
# empty fields from collapsing on read. Shared by the poller (autosave) and
# `cockpit --save`. Requires a running session.
#
# The `-f` filter EXCLUDES orderly panes (@orderly set: brief/alpha/bravo). Those
# belong to orderlies-up, which owns the "aide" workspace's lifecycle and recreates
# it on cockpit attach. If we saved them, restore would rebuild a bare "aide" window
# (orderly panes carry no @session_id, so they resume as a plain shell), and then
# orderlies-up would open a SECOND "aide" — splitting the fleet across two tabs.
cockpit_snapshot() {
  local tmux=${COCKPIT_TMUX:-"tmux -L cockpit"} TAB=$'\t' NIL='<nil>'
  printf '@active%s%s\n' "$TAB" "$($tmux display -p -t "$COCKPIT_SESSION" '#{window_name}' 2>/dev/null)"
  $tmux list-panes -s -t "$COCKPIT_SESSION" -f '#{==:#{@orderly},}' \
    -F "#{window_index}${TAB}#{window_name}${TAB}#{?@session_id,#{@session_id},$NIL}${TAB}#{?@cwd,#{@cwd},$NIL}${TAB}#{?@label,#{@label},$NIL}${TAB}#{?@agent,#{@agent},$NIL}${TAB}#{?@orb_server_file,#{@orb_server_file},$NIL}${TAB}#{?@account,#{@account},$NIL}${TAB}#{?@role,#{@role},$NIL}" 2>/dev/null |
    awk -F "$TAB" -v nil="$NIL" '
      $3 != nil && ($6 == "claude" || $6 == "codex" || $6 == "agy") {
        key=$6 SUBSEP $3; if (seen[key]++) next
      }
      { print }
    '
}

# --- layout store (SQLite) --------------------------------------------------
# The layout used to be a single TSV that the poller rewrote in place every few
# seconds. That made the CURRENT grid the only grid we knew about: when a
# restore dropped a workspace, the next autosave — five seconds later — wrote
# the loss over the only evidence of it, so there was nothing left to recover
# from or even diagnose against. Snapshots are now append-only rows, so every
# save keeps its predecessors and a bad restore can be diffed and undone.
# sqlite3 is already a hard dependency (santa's index, above).
COCKPIT_LAYOUT_DB="${COCKPIT_LAYOUT_DB:-${XDG_STATE_HOME:-$HOME/.local/state}/cockpit/layout.db}"
COCKPIT_LAYOUT_KEEP="${COCKPIT_LAYOUT_KEEP:-200}"   # snapshots retained per session

# SQL string literal from arbitrary text — the ONLY quoting rule that matters is
# doubling single quotes. Everything else (tabs, newlines, backslashes) is
# literal inside a SQLite string, which is precisely why storage stopped being
# the fragile part: no delimiter can be confused with content.
ck_sqesc() { local s="${1//\'/\'\'}"; printf "'%s'" "$s"; }

cockpit_layout_init() {
  mkdir -p "$(dirname "$COCKPIT_LAYOUT_DB")" 2>/dev/null || true
  # stdout is silenced deliberately: PRAGMA journal_mode echoes "wal", and this
  # runs inside command substitutions that would otherwise swallow it as data.
  sqlite3 "$COCKPIT_LAYOUT_DB" >/dev/null 2>&1 <<'SQL'
PRAGMA journal_mode=WAL;
CREATE TABLE IF NOT EXISTS snapshots(
  id      INTEGER PRIMARY KEY AUTOINCREMENT,
  at      INTEGER NOT NULL,
  session TEXT    NOT NULL,
  active  TEXT    NOT NULL DEFAULT '');
CREATE TABLE IF NOT EXISTS panes(
  snapshot_id INTEGER NOT NULL REFERENCES snapshots(id) ON DELETE CASCADE,
  seq         INTEGER NOT NULL,
  win         TEXT    NOT NULL DEFAULT '',
  workspace   TEXT    NOT NULL DEFAULT '',
  session_id  TEXT    NOT NULL DEFAULT '',
  cwd         TEXT    NOT NULL DEFAULT '',
  label       TEXT    NOT NULL DEFAULT '',
  agent       TEXT    NOT NULL DEFAULT '',
  role            TEXT NOT NULL DEFAULT '',
  PRIMARY KEY(snapshot_id, seq));
CREATE INDEX IF NOT EXISTS idx_snapshots_session_at ON snapshots(session, at DESC);
SQL
  # CREATE TABLE IF NOT EXISTS does not add columns to an existing layout DB.
  # Each ALTER is race-tolerant: another poller may win between the probe and
  # the write, in which case the final probe is the authority.
  local name spec
  while IFS='|' read -r name spec; do
    [[ "$(sqlite3 "$COCKPIT_LAYOUT_DB" "SELECT count(*) FROM pragma_table_info('panes') WHERE name='$name';" 2>/dev/null)" == 1 ]] && continue
    sqlite3 "$COCKPIT_LAYOUT_DB" "ALTER TABLE panes ADD COLUMN $name $spec;" >/dev/null 2>&1 \
      || [[ "$(sqlite3 "$COCKPIT_LAYOUT_DB" "SELECT count(*) FROM pragma_table_info('panes') WHERE name='$name';" 2>/dev/null)" == 1 ]] \
      || return 1
  done <<'COLUMNS'
orb_server_file|TEXT NOT NULL DEFAULT ''
account|TEXT NOT NULL DEFAULT ''
role|TEXT NOT NULL DEFAULT ''
COLUMNS
}

# Persist a snapshot (the TSV text cockpit_snapshot prints) as one transaction.
# Older snapshots beyond COCKPIT_LAYOUT_KEEP are pruned here, so the history is
# bounded without a separate sweep.
cockpit_layout_save() {
  local snap="$1" sess="${COCKPIT_SESSION}" NIL='<nil>' sql active="" seq=0
  local f1 f2 f3 f4 f5 f6 f7 f8 f9
  [[ -n "$snap" ]] || return 1
  cockpit_layout_init
  sql="BEGIN IMMEDIATE;"
  # f8 is the Claude account NAME only — never its token. The token is delivered to the pane's child process
  # through tmux's `-e` at creation and is deliberately absent from this row, so the layout DB can be read,
  # copied or diffed without carrying a credential. f9 is the pane's @role tag.
  while IFS=$'\t' read -r f1 f2 f3 f4 f5 f6 f7 f8 f9; do
    [[ "$f1" == "@active" ]] && { active="$f2"; continue; }
    [[ -n "$f1" ]] || continue
    [[ "$f3" == "$NIL" ]] && f3=""; [[ "$f4" == "$NIL" ]] && f4=""
    [[ "$f5" == "$NIL" ]] && f5=""; [[ "$f6" == "$NIL" ]] && f6=""
    [[ "$f7" == "$NIL" ]] && f7=""; [[ "$f8" == "$NIL" ]] && f8=""; [[ "$f9" == "$NIL" ]] && f9=""
    cockpit_account_name_ok "$f8" || f8=""   # a row that is not a valid account name is not one
    cockpit_role_ok "$f9" || f9=""           # a row that is not a valid role is not one
    sql+="INSERT INTO panes(snapshot_id,seq,win,workspace,session_id,cwd,label,agent,orb_server_file,account,role) VALUES("
    sql+="(SELECT MAX(id) FROM snapshots),$seq,$(ck_sqesc "$f1"),$(ck_sqesc "$f2"),"
    sql+="$(ck_sqesc "$f3"),$(ck_sqesc "$f4"),$(ck_sqesc "$f5"),$(ck_sqesc "$f6"),"
    sql+="$(ck_sqesc "$f7"),$(ck_sqesc "$f8"),$(ck_sqesc "$f9"));"
    seq=$((seq+1))
  done <<<"$snap"
  (( seq > 0 )) || return 1        # never persist an empty grid over a good one
  sql="BEGIN IMMEDIATE;INSERT INTO snapshots(at,session,active) VALUES($(date +%s),$(ck_sqesc "$sess"),$(ck_sqesc "$active"));${sql#BEGIN IMMEDIATE;}"
  sql+="DELETE FROM panes WHERE snapshot_id IN (SELECT id FROM snapshots WHERE session=$(ck_sqesc "$sess") ORDER BY at DESC, id DESC LIMIT -1 OFFSET $COCKPIT_LAYOUT_KEEP);"
  sql+="DELETE FROM snapshots WHERE session=$(ck_sqesc "$sess") AND id NOT IN (SELECT id FROM snapshots WHERE session=$(ck_sqesc "$sess") ORDER BY at DESC, id DESC LIMIT $COCKPIT_LAYOUT_KEEP);"
  sql+="COMMIT;"
  printf '%s' "$sql" | sqlite3 "$COCKPIT_LAYOUT_DB" 2>/dev/null
}

# Print a stored snapshot back in cockpit_snapshot's TSV form, newest first by
# default; pass an offset (1 = the one before it) to walk back through history.
# Emitting the same shape the poller captures keeps restore's parser the single
# reader of that format.
cockpit_layout_load() {
  local back="${1:-0}" sess="${COCKPIT_SESSION}" sid
  [[ -f "$COCKPIT_LAYOUT_DB" ]] || return 1
  sid=$(sqlite3 "$COCKPIT_LAYOUT_DB" \
    "SELECT id FROM snapshots WHERE session=$(ck_sqesc "$sess") ORDER BY at DESC, id DESC LIMIT 1 OFFSET $back;" 2>/dev/null)
  [[ -n "$sid" ]] || return 1
  cockpit_layout_emit "$sid"
}

# Same, addressed by the snapshot id `cockpit --history` prints. An OFFSET is a
# moving target — the poller appends while you are deciding, so the "3 back" you
# read is not the "3 back" you restore. The id never moves, which is what you
# want when the snapshot you are reaching for is the one good grid in the list.
cockpit_layout_load_id() {
  local id="${1:-}" sess="${COCKPIT_SESSION}" sid
  [[ -f "$COCKPIT_LAYOUT_DB" && "$id" =~ ^[0-9]+$ ]] || return 1
  sid=$(sqlite3 "$COCKPIT_LAYOUT_DB" \
    "SELECT id FROM snapshots WHERE id=$id AND session=$(ck_sqesc "$sess");" 2>/dev/null)
  [[ -n "$sid" ]] || return 1
  cockpit_layout_emit "$sid"
}

# Shared row emitter for both addressing modes above. $1 is a snapshot id that
# the caller has already resolved (and confirmed belongs to this session).
cockpit_layout_emit() {
  local sid="$1" TAB=$'\t' NIL='<nil>'
  sqlite3 -separator "$TAB" "$COCKPIT_LAYOUT_DB" \
    "SELECT '@active', active FROM snapshots WHERE id=$sid;" 2>/dev/null
  sqlite3 -separator "$TAB" "$COCKPIT_LAYOUT_DB" \
    "SELECT win, workspace,
            CASE WHEN session_id='' THEN '$NIL' ELSE session_id END,
            CASE WHEN cwd='' THEN '$NIL' ELSE cwd END,
            CASE WHEN label='' THEN '$NIL' ELSE label END,
            CASE WHEN agent='' THEN '$NIL' ELSE agent END,
            CASE WHEN orb_server_file='' THEN '$NIL' ELSE orb_server_file END,
            CASE WHEN account='' THEN '$NIL' ELSE account END,
            CASE WHEN role='' THEN '$NIL' ELSE role END
     FROM panes WHERE snapshot_id=$sid ORDER BY seq;" 2>/dev/null
}

# "id<TAB>workspaces<TAB>panes" for the snapshot at offset $1 (0 = newest).
cockpit_layout_stats() {
  local back="${1:-0}" sess="${COCKPIT_SESSION}" TAB=$'\t'
  [[ -f "$COCKPIT_LAYOUT_DB" ]] || return 1
  sqlite3 -separator "$TAB" "$COCKPIT_LAYOUT_DB" \
    "SELECT s.id, COUNT(DISTINCT p.workspace), COUNT(p.seq)
     FROM snapshots s LEFT JOIN panes p ON p.snapshot_id=s.id
     WHERE s.session=$(ck_sqesc "$sess")
     GROUP BY s.id ORDER BY s.at DESC, s.id DESC LIMIT 1 OFFSET $back;" 2>/dev/null
}

# Same shape, for the RICHEST of the last $1 snapshots (most workspaces, then most
# panes). Restore uses this to notice that the layout it is about to rebuild is a
# fraction of a grid that existed an hour ago — the shape of a mass-close or a
# half-failed restore, which is otherwise invisible until the workspaces are gone.
cockpit_layout_peak() {
  local lim="${1:-30}" sess="${COCKPIT_SESSION}" TAB=$'\t'
  [[ -f "$COCKPIT_LAYOUT_DB" ]] || return 1
  sqlite3 -separator "$TAB" "$COCKPIT_LAYOUT_DB" \
    "SELECT id, ws, panes FROM (
       SELECT s.id AS id, COUNT(DISTINCT p.workspace) AS ws, COUNT(p.seq) AS panes, s.at AS at
       FROM snapshots s LEFT JOIN panes p ON p.snapshot_id=s.id
       WHERE s.session=$(ck_sqesc "$sess")
       GROUP BY s.id ORDER BY s.at DESC, s.id DESC LIMIT $lim)
     ORDER BY ws DESC, panes DESC, id DESC LIMIT 1;" 2>/dev/null
}

# The most recently recorded @account for a session id, across this cockpit session's ENTIRE snapshot
# history (not just the newest snapshot) — a session dormant long enough to need resuming has usually
# rotated out of the newest snapshot already. Empty output (rc 0) covers two indistinguishable-and-
# correctly-so cases: the session's most recent recorded pane ran on the default account, or the session
# has no history at all — both mean "nothing to auto-rebind to". A row that fails cockpit_account_name_ok
# (shouldn't happen — cockpit_layout_save already validates on the way in — but never trust a persisted
# value blindly) is treated the same as empty rather than propagated.
cockpit_session_last_account() {
  local sid="${1:-}" sess="${COCKPIT_SESSION}" result
  local name root
  if [[ "$sid" =~ ^[A-Za-z0-9_-]+$ ]]; then
    while IFS=$'\t' read -r name root; do
      if [[ "$name" != default ]] && find "$root/projects" -maxdepth 2 -name "$sid.jsonl" -print -quit 2>/dev/null | grep -q .; then
        printf '%s' "$name"; return 0
      fi
    done < <("$COCKPIT_PROFILE_TOOL" roots)
  fi
  [[ -n "$sid" && -f "$COCKPIT_LAYOUT_DB" ]] || { printf ''; return 0; }
  result=$(sqlite3 "$COCKPIT_LAYOUT_DB" \
    "SELECT p.account FROM panes p JOIN snapshots s ON s.id = p.snapshot_id
     WHERE s.session=$(ck_sqesc "$sess") AND p.session_id=$(ck_sqesc "$sid")
     ORDER BY s.at DESC, s.id DESC LIMIT 1;" 2>/dev/null)
  cockpit_account_name_ok "$result" && printf '%s' "$result" || printf ''
}

# One-time adoption of the pre-SQLite TSV so an upgrade doesn't start blind.
cockpit_layout_import_legacy() {
  local tsv="${1:-}" n
  [[ -s "$tsv" ]] || return 0
  cockpit_layout_init
  n=$(sqlite3 "$COCKPIT_LAYOUT_DB" "SELECT COUNT(*) FROM snapshots WHERE session=$(ck_sqesc "$COCKPIT_SESSION");" 2>/dev/null)
  [[ "${n:-0}" == 0 ]] || return 0
  cockpit_layout_save "$(cat "$tsv")" && echo "cockpit: imported legacy layout from $tsv" >&2
}

# The window the user is currently viewing = the active workspace. Helpers that
# add/remove/retarget panes act on THIS window, not a hardcoded :0, so they work
# whichever workspace you're in. Falls back to :0 if nothing's resolvable.
cockpit_cur_window() {
  local tmux=${COCKPIT_TMUX:-"tmux -L cockpit"} w
  w=$($tmux display -p -t "$COCKPIT_SESSION" '#{window_id}' 2>/dev/null)
  echo "${w:-$COCKPIT_SESSION:0}"
}

# --- soft-close bookkeeping -------------------------------------------------
# How many workspaces would SURVIVE the closes already in flight. A window marked
# @closing is still a live tmux window for the whole grace period, and a window
# marked @graveyard is a holding pen for a removed pane, not a workspace — so
# counting raw `list-windows` overstates what's left. That overstatement is what
# made "can't close the last workspace" a guard in name only: hold Alt-W down and
# every press sees all 24 windows still standing, marks another one, and moves on,
# until the whole grid is counting down at once (2026-08-12: 23 lost that way).
cockpit_ws_open_count() {
  local tmux=${COCKPIT_TMUX:-"tmux -L cockpit"} n=0 closing graveyard
  while IFS=$'\t' read -r closing graveyard; do
    [[ -z "$closing" && -z "$graveyard" ]] && n=$((n+1))
  done < <($tmux list-windows -t "$COCKPIT_SESSION" -F "#{@closing}"$'\t'"#{@graveyard}" 2>/dev/null)
  printf '%s' "$n"
}

# Pending-close undo STACK ("window_id:token" entries, newest last). This was a
# single global slot, so N closes inside one grace period left only the newest
# recoverable and orphaned the other N-1 while they were still alive and undoable.
# @undo_win/@undo_tok are kept as a mirror of the top entry: they are the legacy
# read path and what tests/pane-release.sh asserts against.
cockpit_ws_undo_push() {
  local tmux=${COCKPIT_TMUX:-"tmux -L cockpit"} win="$1" tok="$2" stack
  stack=$($tmux show -gqv @undo_ws_stack 2>/dev/null)
  $tmux set -g @undo_ws_stack "${stack:+$stack }$win:$tok"
  $tmux set -g @undo_kind ws; $tmux set -g @undo_win "$win"; $tmux set -g @undo_tok "$tok"
}

# Print "window_id<TAB>token" for the newest entry that is STILL a pending close,
# dropping it and any stale entries above it. A window that was already reaped or
# re-closed carries a different @closing token, so a stale entry can never
# resurrect it. Returns 1 when nothing is recoverable.
cockpit_ws_undo_pop() {
  local tmux=${COCKPIT_TMUX:-"tmux -L cockpit"} entry win tok
  local -a stack=()
  read -r -a stack <<<"$($tmux show -gqv @undo_ws_stack 2>/dev/null)"
  while (( ${#stack[@]} )); do
    entry="${stack[-1]}"; unset 'stack[-1]'
    win="${entry%%:*}"; tok="${entry#*:}"
    if [[ -n "$win" && -n "$tok" && "$($tmux show -wqv -t "$win" @closing 2>/dev/null)" == "$tok" ]]; then
      $tmux set -g @undo_ws_stack "${stack[*]-}"
      # re-point the legacy mirror at the new top (empty once the stack is drained)
      local top="${stack[-1]-}"
      $tmux set -g @undo_win "${top%%:*}"; $tmux set -g @undo_tok "${top#*:}"
      printf '%s\t%s' "$win" "$tok"; return 0
    fi
  done
  $tmux set -g @undo_ws_stack ""; $tmux set -g @undo_win ""; $tmux set -g @undo_tok ""
  return 1
}

# How many closes are still pending and recoverable — what Alt-u has left to give.
cockpit_ws_undo_pending() {
  local tmux=${COCKPIT_TMUX:-"tmux -L cockpit"} entry win tok n=0
  local -a stack=()
  read -r -a stack <<<"$($tmux show -gqv @undo_ws_stack 2>/dev/null)"
  for entry in "${stack[@]}"; do
    win="${entry%%:*}"; tok="${entry#*:}"
    [[ -n "$win" && -n "$tok" && "$($tmux show -wqv -t "$win" @closing 2>/dev/null)" == "$tok" ]] && n=$((n+1))
  done
  printf '%s' "$n"
}

# Resolve a target workspace WINDOW id by name: reuse if it exists, else create
# one (as a bare shell). Empty name → the workspace currently in view. Shared by
# cockpit-spawn and cockpit-send so remote/scripted placement matches the picker.
cockpit_resolve_workspace() {
  local tmux=${COCKPIT_TMUX:-"tmux -L cockpit"} name="$1" w
  [[ -n "$name" ]] || { cockpit_cur_window; return; }
  w=$($tmux list-windows -t "$COCKPIT_SESSION" -f "#{==:#{window_name},$name}" -F '#{window_id}' 2>/dev/null | head -1)
  [[ -n "$w" ]] || w=$($tmux new-window -t "$COCKPIT_SESSION" -P -F '#{window_id}' -n "$name" "bash -l" 2>/dev/null)
  echo "$w"
}

# Canonical managed-pane metadata belongs to the Cockpit launch/adoption path.
# @state is deliberately cleared here: only cockpit-poller projects it after a
# known session is available. This prevents a reused pane from carrying a prior
# session's state into a new provider process.
cockpit_clear_projection() {
  local pane="$1" tmux=${COCKPIT_TMUX:-"tmux -L cockpit"}
  $tmux set -p -t "$pane" @state ""
  $tmux set -p -t "$pane" @hook_state ""
  $tmux set -p -t "$pane" @hook_at ""
}

cockpit_stamp_known_agent() { # pane session-id cwd label agent [role]
  local pane="$1" sid="$2" cwd="$3" label="$4" agent="$5" role="${6:-}" tmux=${COCKPIT_TMUX:-"tmux -L cockpit"}
  cockpit_clear_projection "$pane"
  $tmux set -p -t "$pane" @session_id "$sid"
  $tmux set -p -t "$pane" @cwd "$cwd"
  $tmux set -p -t "$pane" @label "$(ck_clean_label "$label")"
  $tmux set -p -t "$pane" @agent "$agent"
  $tmux set -p -t "$pane" @born ""
  $tmux set -p -t "$pane" @badge "starting"
  [[ -z "$role" ]] || $tmux set -p -t "$pane" @role "$role"
}

cockpit_stamp_pending_agent() { # pane cwd label agent [role]
  local pane="$1" cwd="$2" label="$3" agent="$4" role="${5:-}" tmux=${COCKPIT_TMUX:-"tmux -L cockpit"}
  cockpit_clear_projection "$pane"
  $tmux set -p -t "$pane" @session_id ""
  $tmux set -p -t "$pane" @cwd "$cwd"
  $tmux set -p -t "$pane" @label "$(ck_clean_label "$label")"
  $tmux set -p -t "$pane" @agent "$agent"
  $tmux set -p -t "$pane" @born "$(date +%s)"
  $tmux set -p -t "$pane" @badge "starting"
  [[ -z "$role" ]] || $tmux set -p -t "$pane" @role "$role"
}

# --- seeded first-turn requests (cockpit-spawn --request-id …) ---------------
# Durable, prompt-free request records for atomically-seeded Claude launches.
# One compact mode-0600 JSON file per request under a mode-0700 state dir; the
# file name is a digest of the caller's request id (ids may carry ':' etc. and
# must never influence a filesystem path). NO prompt content is ever stored
# here — only identity, digest/byte material, binding, and status.
COCKPIT_SEED_DIR_DEFAULT="${XDG_STATE_HOME:-$HOME/.local/state}/cockpit/seeds"
# The seed state dir must be a REAL directory (never a symlink) OWNED by the current user, private (0700).
# Everything below fails closed when it is not — a symlinked or foreign-owned state dir would let a planted
# leaf redirect record/staging writes onto an external victim file.
cockpit_seed_dir() {
  local d="${COCKPIT_SEED_DIR:-$COCKPIT_SEED_DIR_DEFAULT}"
  [[ -L "$d" ]] && return 1
  mkdir -p "$d" 2>/dev/null || true
  [[ ! -L "$d" && -d "$d" && -O "$d" ]] || return 1
  chmod 700 "$d" 2>/dev/null || return 1
  printf '%s' "$d"
}
cockpit_seed_record_path() {  # $1 = request id — fails when the state dir is unavailable/unsafe
  local d; d=$(cockpit_seed_dir) || return 1
  printf '%s/%s.json' "$d" "$(printf '%s' "$1" | sha256sum | cut -c1-40)"
}
cockpit_seed_staging_path() { # $1 = request id — producer-owned protected prompt staging (unlinked at launch)
  local d; d=$(cockpit_seed_dir) || return 1
  printf '%s/%s.prompt' "$d" "$(printf '%s' "$1" | sha256sum | cut -c1-40)"
}
# Every leaf write goes through a private mktemp (O_EXCL, 0600, unpredictable name) followed by rename():
# rename replaces a (possibly attacker-planted) leaf ITSELF and never follows it, so no write can ever be
# redirected through a symlink. Leaves are additionally refused outright when symlinked.
cockpit_seed_write() {        # $1 = path, $2 = one-line json — atomic, symlink-safe, 0600
  local path="$1" json="$2" tmp
  [[ -L "$path" ]] && return 1
  tmp=$(umask 077; mktemp "$(dirname "$path")/.tmp.XXXXXXXX") || return 1
  printf '%s\n' "$json" > "$tmp" || { rm -f "$tmp"; return 1; }
  mv -f "$tmp" "$path"
}
# Claim a lock file safely: refuse a symlink leaf; create-if-absent with noclobber (O_EXCL — refuses to
# follow even a dangling planted symlink); verify a plain regular file remains.
cockpit_seed_locksafe() {     # $1 = lock path
  local lock="$1"
  [[ -L "$lock" ]] && return 1
  if [[ ! -e "$lock" ]]; then ( set -C; umask 077; : > "$lock" ) 2>/dev/null || true; fi
  [[ -f "$lock" && ! -L "$lock" ]]
}
# flock'd read-modify-write: apply a jq filter (with --arg pairs) to the record
# and persist atomically; echoes the new JSON. Serializes spawn / in-pane
# launcher / hook writers so a status transition can never be torn or doubled.
cockpit_seed_update() {       # $1 = path, $2 = jq filter, rest = jq args
  local path="$1" filter="$2"; shift 2
  [[ -L "$path" ]] && return 1
  cockpit_seed_locksafe "$path.lock" || return 1
  (
    flock -x 9 || exit 1
    local cur new
    [[ -L "$path" ]] && exit 1
    cur=$(cat "$path" 2>/dev/null) || exit 1
    new=$(printf '%s' "$cur" | jq -c "$filter" "$@") || exit 1
    cockpit_seed_write "$path" "$new" || exit 1
    printf '%s' "$new"
  ) 9<"$path.lock"
}

# --- session selection ------------------------------------------------------

# Encode a cwd to its ~/.claude/projects directory name (Claude replaces / and . with -)
# (pure bash: the poller runs this for every pane every cycle, and echo|sed cost two processes each time)
encode_project_dir() { local s="${1//\//-}"; printf '%s\n' "${s//./-}"; }

# Path to a session's JSONL transcript, given id + cwd.
session_jsonl() {
  local id="$1" cwd="$2"
  local root enc hit dir="${2//\//-}"
  dir="${dir//./-}"                   # encode_project_dir, without a subshell per root
  while IFS= read -r root; do
    enc="$root/$dir/$id.jsonl"
    [[ -f "$enc" ]] && { printf '%s' "$enc"; return; }
    hit=$(find "$root" -maxdepth 2 -name "$id.jsonl" 2>/dev/null | head -1)
    [[ -n "$hit" ]] && { printf '%s' "$hit"; return; }
  done < <(cockpit_project_roots)

}

# A session is "live" (running somewhere) if its transcript was written very
# recently. mtime is the reliable signal — Claude appends-and-closes, so lsof
# misses it. Live sessions must NOT be resumed (double-attach corrupts them);
# use wtfocus to jump to those instead.
COCKPIT_LIVE_SECS="${COCKPIT_LIVE_SECS:-150}"
session_is_live() {
  local jsonl="$1" now mtime
  [[ -f "$jsonl" ]] || return 1
  now=$(date +%s); mtime=$(stat -c %Y "$jsonl" 2>/dev/null || echo 0)
  (( now - mtime < COCKPIT_LIVE_SECS ))
}

# Process-based liveness: true if a `claude --resume <id>` is already running
# anywhere. mtime alone misses a live session that's been quiet longer than
# COCKPIT_LIVE_SECS (user reading/thinking/away) — picking it as a "dormant"
# candidate would double-resume it, churning the shared transcript (the source
# of the green/blue flicker) and risking corruption. This is the authoritative
# check; the mtime window stays as a backstop for non-resume launches.
#
# A candidate gather asks this once per row and each pgrep forks: ~20ms × ~104 rows was roughly
# half the four seconds Alt-r/Alt-n spent showing an EMPTY popup before the list appeared. So a
# gather snapshots the process table once (ck_ps_begin) and matches against that.
#
# The cache is opt-in and short-lived on purpose. cockpit-pick re-checks liveness at ACTION time
# to catch a session that went live while the operator was reading the list; that check is a race
# guard and must never consult a table sampled seconds earlier. Outside a gather, _CK_PS is empty
# and the check runs live.
_CK_PS=""
ck_ps_begin() { _CK_PS=$(ps -eo args= 2>/dev/null || true); }
ck_ps_end()   { _CK_PS=""; }

session_is_running() {
  local id="$1"
  [[ -n "$_CK_PS" ]] && { [[ "$_CK_PS" == *"claude --resume $id"* ]]; return; }
  pgrep -f "claude --resume $id" >/dev/null 2>&1
}

# Candidate dormant Claude sessions, newest-first, as: mtime<TAB>claude<TAB>id<TAB>cwd<TAB>title
COCKPIT_MAX_AGE_DAYS="${COCKPIT_MAX_AGE_DAYS:-30}"
_claude_rows() {
  local limit="${1:-16}" id title status cwd jsonl mt n=0 headblk
  local now cutoff; now=$(date +%s); cutoff=$(( now - COCKPIT_MAX_AGE_DAYS*86400 ))
  declare -A ST TL CW
  # Read with \x1f, not tab: tab is IFS-whitespace, so an empty title field would
  # collapse and shift cwd into title. And flatten newlines/tabs out of the title
  # IN SQL — read is line-based, so a title with an embedded newline used to split
  # the row and leave an empty id → `ST[$id]: bad array subscript` crash.
  while IFS=$'\x1f' read -r id status title cwd; do
    [[ -n "$id" ]] || continue
    ST[$id]="$status"; TL[$id]="$title"; CW[$id]="$cwd"
  done < <(sqlite3 -separator $'\x1f' "$SANTA_DB" \
    "SELECT id, status, replace(replace(replace(coalesce(nullif(summary_title,''), substr(first_user_text,1,80), ''),char(10),' '),char(13),' '),char(9),' '), coalesce(cwd,'') FROM sessions;")
  while IFS=$'\t' read -r mt jsonl; do
    (( ${mt%.*} < cutoff )) && break                # sorted newest-first → rest are older
    id=$(basename "$jsonl" .jsonl)
    [[ "${ST[$id]:-active}" == "completed" || "${ST[$id]:-}" == "archived" ]] && continue
    session_is_running "$id" && continue
    # mtime is already in $mt from find; session_is_live would fork stat+date to rediscover it
    (( now - ${mt%.*} < COCKPIT_LIVE_SECS )) && continue
    cwd="${CW[$id]:-}"; title="${TL[$id]:-}"
    if [[ -z "$cwd" || -z "$title" ]]; then
      # Not (fully) indexed by santa. Read only the head — cwd is on every event
      # line and the first user message is near the top — instead of parsing the
      # whole transcript. santa's own `claude -p` runs flood the recent-by-mtime
      # list; skip those cheaply here rather than full-file-jq'ing each to find out.
      headblk=$(head -n 80 "$jsonl" 2>/dev/null)
      [[ "$headblk" == *'<<santa-claude-internal>>'* ]] && continue
      [[ -z "$cwd" ]] && cwd=$(jq -r 'select(.cwd)|.cwd' <<<"$headblk" 2>/dev/null | head -1)
      [[ -z "$title" ]] && title=$(jq -r 'select(.type=="user") | (.message.content | if type=="string" then . else (map(select(.type=="text").text)|join(" ")) end)' <<<"$headblk" 2>/dev/null | grep -v '^$' | head -1 | tr '\n' ' ' | cut -c1-100 || true)
    fi
    [[ -z "$cwd" ]] && continue
    [[ "$title" == "<<santa-claude-internal>>"* ]] && continue
    [[ -z "$title" ]] && title="(untitled)"
    printf '%s\tclaude\t%s\t%s\t%s\n' "${mt%.*}" "$id" "$cwd" "$title"
    n=$((n+1)); (( n >= limit )) && break
  done < <(while IFS= read -r root; do find "$root" -maxdepth 2 -name '*.jsonl' -printf '%T@\t%p\n' 2>/dev/null; done < <(cockpit_project_roots) | sort -rn)
}

# Candidate dormant Codex sessions, newest-first, as: mtime<TAB>codex<TAB>id<TAB>cwd<TAB>title
_codex_rows() {
  local limit="${1:-16}" f id cwd title mt n=0
  local now cutoff; now=$(date +%s); cutoff=$(( now - COCKPIT_MAX_AGE_DAYS*86400 ))
  [[ -d "$CODEX_SESSIONS" ]] || return 0
  # santa indexes codex sessions too — pull status/title/cwd from the DB (keyed by id)
  # so we don't full-file-jq every rollout for its title. No provider filter: keying by
  # the codex id is enough, and it works on a DB that predates the provider column.
  declare -A ST TL CW
  # Read with \x1f, not tab: tab is IFS-whitespace, so an empty title field would
  # collapse and shift cwd into title. And flatten newlines/tabs out of the title
  # IN SQL — read is line-based, so a title with an embedded newline used to split
  # the row and leave an empty id → `ST[$id]: bad array subscript` crash.
  while IFS=$'\x1f' read -r id status title cwd; do
    [[ -n "$id" ]] || continue
    ST[$id]="$status"; TL[$id]="$title"; CW[$id]="$cwd"
  done < <(sqlite3 -separator $'\x1f' "$SANTA_DB" \
    "SELECT id, status, replace(replace(replace(coalesce(nullif(summary_title,''), substr(first_user_text,1,80), ''),char(10),' '),char(13),' '),char(9),' '), coalesce(cwd,'') FROM sessions;")
  while IFS=$'\t' read -r mt f; do
    (( ${mt%.*} < cutoff )) && break
    id=$(basename "$f" | sed -E 's/.*-([0-9a-f-]{36})\.jsonl$/\1/'); [[ -n "$id" ]] || continue
    [[ "${ST[$id]:-active}" == "completed" || "${ST[$id]:-}" == "archived" ]] && continue
    session_is_running_agent codex "$id" && continue
    (( now - ${mt%.*} < COCKPIT_LIVE_SECS )) && continue   # $mt from find; no stat/date fork
    cwd="${CW[$id]:-}"
    [[ -z "$cwd" ]] && cwd=$(jq -r 'select(.type=="session_meta")|.payload.cwd // empty' <<<"$(head -1 "$f")" 2>/dev/null)
    [[ -n "$cwd" ]] || continue
    title="${TL[$id]:-}"
    # Fallback only for codex rollouts santa hasn't ingested yet: read the head, not
    # the whole transcript — the first user_message sits just after session_meta/turn_context.
    [[ -z "$title" ]] && title=$(head -n 40 "$f" 2>/dev/null | jq -rc 'select(.payload.type=="user_message")|.payload.message' 2>/dev/null | grep -v '^$' | head -1 | tr '\n' ' ' | cut -c1-100)
    [[ -n "$title" ]] || title="(codex ${id:0:8})"
    printf '%s\tcodex\t%s\t%s\t%s\n' "${mt%.*}" "$id" "$cwd" "$title"
    n=$((n+1)); (( n >= limit )) && break
  done < <(find "$CODEX_SESSIONS" -type f -name 'rollout-*.jsonl' -printf '%T@\t%p\n' 2>/dev/null | sort -rn)
}

# Candidate dormant Antigravity sessions from history.jsonl, newest-first, as: mtime<TAB>agy<TAB>id<TAB>cwd<TAB>title
# One row per conversationId: its latest prompt timestamp (ms → s), its workspace, and the first
# non-slash-command prompt as the title (else the id's first 8 characters).
_agy_rows() {
  local limit="${1:-16}" hist="$AGY_HOME/history.jsonl" now cutoff mt id cwd title n=0
  [[ -f "$hist" ]] || return 0
  now=$(date +%s); cutoff=$(( now - COCKPIT_MAX_AGE_DAYS*86400 ))
  while IFS=$'\t' read -r mt id cwd title; do
    [[ -n "$id" && "$cwd" == /* ]] || continue
    (( mt < cutoff )) && break
    [[ -f "$AGY_HOME/conversations/$id.db" ]] || continue
    session_is_running_agent agy "$id" && continue
    (( now - mt < COCKPIT_LIVE_SECS )) && continue
    [[ -n "$title" ]] || title="(agy ${id:0:8})"
    printf '%s\tagy\t%s\t%s\t%s\n' "$mt" "$id" "$cwd" "$title"
    n=$((n+1)); (( n >= limit )) && break
  done < <(jq -rs '
      map(select(.conversationId != null and (.workspace // "") != ""))
      | group_by(.conversationId)
      | map({id: .[0].conversationId, cwd: (sort_by(.timestamp) | last | .workspace),
             mt: ((map(.timestamp) | max) / 1000 | floor),
             title: ([.[] | select((.type // "") != "slash_command" and ((.display // "") | startswith("/") | not)) | .display] | first // "")})
      | sort_by(-.mt) | .[]
      | [.mt, .id, .cwd, (.title | gsub("[\n\r\t]"; " ") | .[0:100])] | @tsv' "$hist" 2>/dev/null)
}

# Merged candidate sessions across agents, most-recent first.
# Output TSV: id<TAB>cwd<TAB>title<TAB>agent   (limit via $1, default 6)
cockpit_candidates() {
  local limit="${1:-6}"
  ck_ps_begin                          # one ps for the whole gather; see session_is_running
  { _claude_rows $((limit + 12)); _codex_rows $((limit + 12)); _agy_rows $((limit + 12)); } \
    | sort -t$'\t' -k1,1 -rn | head -n "$limit" \
    | awk -F'\t' 'BEGIN{OFS="\t"}{print $3,$4,$5,$2}'   # mtime,agent,id,cwd,title → id,cwd,title,agent
  ck_ps_end
}

# Distinct working directories you've worked in recently, newest first, filtered
# to ones that still exist — for the new-session picker (Alt-N). $1 = limit.
cockpit_recent_cwds() {
  local limit="${1:-15}" d
  sqlite3 "$SANTA_DB" \
    "SELECT cwd FROM sessions WHERE coalesce(cwd,'')<>'' \
     GROUP BY cwd ORDER BY MAX(coalesce(last_active_at, ended_at, started_at)) DESC \
     LIMIT $((limit*2));" 2>/dev/null \
  | while IFS= read -r d; do [[ -d "$d" ]] && echo "$d"; done | head -n "$limit"
}

# Adopt a just-started session: the newest transcript under <cwd>'s project dir
# modified after <born-epoch>. Used by the poller to bind a freshly-spawned
# `claude` (no --resume, so no id up front) to its pane once Claude writes.
cockpit_adopt() {
  local cwd="$1" born="$2" account="${3:-}" dir f config
  dir="$PROJECTS_DIR/$(encode_project_dir "$cwd")"
  if [[ -n "$account" && -f "$COCKPIT_ACCOUNTS_DIR/$account.configdir" ]]; then
    read -r config < "$COCKPIT_ACCOUNTS_DIR/$account.configdir"
    dir="$config/projects/$(encode_project_dir "$cwd")"
  fi
  [[ -d "$dir" ]] || return 0
  f=$(find "$dir" -maxdepth 1 -name '*.jsonl' -newermt "@$born" -printf '%T@\t%p\n' 2>/dev/null \
      | sort -rn | head -1 | cut -f2)
  [[ -n "$f" ]] && basename "$f" .jsonl
}

# --- state classification ---------------------------------------------------
# Reads a transcript tail + mtime, prints one of: working|idle|needs-input|dead
# Tunables via env: COCKPIT_WORKING_SECS (working window, default 12),
# COCKPIT_NEEDS_SECS (quiet-on-a-pending-tool before "needs-input", default 25)

# Classify by the LAST transcript event FIRST, using mtime only to distinguish
# an in-progress turn (file moving) from a stalled one. This ordering matters:
# `claude --resume` rewrites a transcript on load, bumping its mtime with no
# work happening. An mtime-first rule therefore paints every freshly-resumed
# pane "working", then latches it "just-finished" the moment it settles — the
# blue/grey churn you saw across all panes. The tail is authoritative: a turn
# that ended (end_turn) is idle no matter how fresh the file is.
classify_state() {
  local jsonl="$1"
  [[ -f "$jsonl" ]] || { echo dead; return; }
  local now mtime
  now=$(date +%s); mtime=$(stat -c %Y "$jsonl" 2>/dev/null || echo 0)
  agent_state claude "$(agent_facts claude "$jsonl")" $(( now - mtime ))
  echo "$CK_STATE"
}

# Classification is split in two so the poller can skip re-reading a transcript that has not changed:
# agent_facts reads what the state depends on, and agent_state decides from those facts plus the transcript's
# age, which keeps moving while the file stands still (needs-input after COCKPIT_NEEDS_SECS, settled after
# COCKPIT_WORKING_SECS).
#   claude: "stop_reason|wants_tool|has_result" from the last line, in one jq instead of three. The separator is
#           not whitespace, so an empty stop reason cannot shift the later fields when read back.
#   codex:  the most recent turn boundary (see classify_codex).
agent_facts() {  # agent jsonl
  case "$1" in
    codex) { tac "$2" 2>/dev/null | grep -m1 -oE '"(task_started|task_complete|turn_aborted)"' | tr -d '"'; } || true;;
    agy) :;;   # a SQLite db has no readable last line; state comes from its age alone (see agent_state)
    *) tail -1 "$2" 2>/dev/null | jq -r '[(.message.stop_reason // ""),
         ([.message.content[]? | select(.type=="tool_use")] | length>0),
         (if .type=="user" then ([.message.content[]? | select(.type=="tool_result")] | length>0) else false end)
       ] | map(tostring) | join("|")' 2>/dev/null;;
  esac
}

# The state for those facts at a given age, in CK_STATE: a variable rather than output, so the poller decides
# for every pane on every cycle without a subshell.
agent_state() {  # agent facts age
  local stop wants_tool has_result age="$3"
  if [[ "$1" == agy ]]; then
    :   # no transcript semantics: fall through to the age rule below
  elif [[ "$1" == codex ]]; then
    case "$2" in
      task_started)               CK_STATE=working; return;;
      task_complete|turn_aborted) CK_STATE=idle; return;;
    esac
  else
    IFS='|' read -r stop wants_tool has_result <<<"$2"
    # finished turn — assistant is done, waiting on the human → idle (even if the
    # mtime is fresh from a resume rewrite).
    if [[ "$stop" == "end_turn" || "$stop" == "stop_sequence" ]]; then CK_STATE=idle; return; fi
    # tool/permission requested, no result yet: a turn IS in progress. Stay
    # 'working' through normal tool runs and thinking pauses; only flag
    # needs-input once it's been quiet long enough to look genuinely blocked.
    if [[ "$stop" == "tool_use" || "$wants_tool" == "true" ]] && [[ "$has_result" != "true" ]]; then
      (( age >= ${COCKPIT_NEEDS_SECS:-25} )) && CK_STATE=needs-input || CK_STATE=working
      return
    fi
  fi
  # mid-turn (partial message / tool result just landed), or a Codex rollout with
  # no turn boundary yet: 'working' while recently written, else settled. The
  # window is wide (COCKPIT_WORKING_SECS) so streaming/thinking gaps don't flip
  # green↔blue on an active pane.
  (( age < ${COCKPIT_WORKING_SECS:-12} )) && CK_STATE=working || CK_STATE=idle
}

# Seconds since last transcript activity (for "idle 6m" labels)
idle_seconds() {
  local jsonl="$1" now mtime
  [[ -f "$jsonl" ]] || { echo 999999; return; }
  now=$(date +%s)
  if [[ "$jsonl" == *.db ]]; then mtime=$(agy_stat "$jsonl"); mtime="${mtime% *}"; else mtime=$(stat -c %Y "$jsonl" 2>/dev/null || echo 0); fi
  mtime="${mtime:-0}"
  echo $(( now - mtime ))
}

# --- multi-agent provider layer (claude | codex) ----------------------------
# Each pane carries @agent; these dispatch transcript-location, classification
# and the resume command per provider so cockpit handles both side by side.

# Codex rollout for a session id: ~/.codex/sessions/YYYY/MM/DD/rollout-…-<uuid>.jsonl
codex_transcript() { find "$CODEX_SESSIONS" -type f -name "*-$1.jsonl" 2>/dev/null | head -1; }

# Transcript file for (agent, id, cwd).
agent_transcript() {
  case "$1" in
    codex) codex_transcript "$2";;
    agy) if [[ "$2" =~ ^[0-9a-fA-F-]{36}$ && -f "$AGY_HOME/conversations/$2.db" ]]; then printf '%s' "$AGY_HOME/conversations/$2.db"; fi;;
    *) session_jsonl "$2" "$3";;
  esac
}

# "mtime size" of an agy conversation db, taking the newer of the db and its -wal (SQLite WAL mode writes
# the -wal while the db itself stays still). Prints nothing when the db is missing.
agy_stat() {
  local db="$1" a b
  a=$(stat -c '%Y %s' -- "$db" 2>/dev/null) || return 0
  b=$(stat -c '%Y %s' -- "$db-wal" 2>/dev/null) || { printf '%s' "$a"; return; }
  (( ${b% *} > ${a% *} )) && printf '%s' "$b" || printf '%s' "$a"
}

# Classify a Codex rollout's live state. Last event_msg/task_complete = idle;
# a response_item/function_call awaiting output that's gone quiet = needs-input;
# fresh file = working.
# Codex live state from the most-recent TURN BOUNDARY, not the last raw event.
# A `task_started` with no following `task_complete` means a turn is in progress
# — running a tool (even a long `sleep`), searching, or thinking → working.
# `task_complete` / `turn_aborted` → idle. Codex (auto-approve) emits no
# "awaiting approval" event, so there's no reliable needs-input signal and we
# never flag it — a long pending function_call is a running tool, not a block.
classify_codex() {
  local j="$1" now mtime
  [[ -f "$j" ]] || { echo dead; return; }
  now=$(date +%s); mtime=$(stat -c %Y "$j" 2>/dev/null || echo 0)
  agent_state codex "$(agent_facts codex "$j")" $(( now - mtime ))
  echo "$CK_STATE"
}

classify_agy() {
  local j="$1" st
  st=$(agy_stat "$j"); [[ -n "$st" ]] || { echo dead; return; }
  agent_state agy "" $(( $(date +%s) - ${st% *} ))
  echo "$CK_STATE"
}

# Two-letter picker badge for an agent kind.
cockpit_agent_tag() { case "$1" in codex) echo cx;; agy) echo ag;; *) echo cl;; esac; }

agent_classify() { case "$1" in codex) classify_codex "$2";; agy) classify_agy "$2";; *) classify_state "$2";; esac; }

# The directory a claude session must be resumed FROM. `claude --resume <id>`
# resolves the id inside the project dir derived from its CWD, so resuming from
# anywhere else fails outright ("No conversation found with session ID") and the
# pane dies on the spot. A pane's recorded @cwd is NOT reliable for this: the
# Claude hook restamps it from the session's LIVE cwd (see cockpit-hook), so a
# session that started in ~/work and cd'd into ~/work/sub ends up recorded under
# the subdirectory while its transcript stays in the original project dir. That
# drift is invisible until a restore, which then silently deletes the workspace.
#
# So: keep the recorded cwd when it genuinely owns the transcript, else recover
# the launch cwd from the transcript itself (its first entry records it) and use
# that — but only when it encodes back to the directory the transcript actually
# lives in, so a malformed transcript can never redirect us somewhere arbitrary.
claude_launch_cwd() {   # id cwd → a cwd that can resume this session
  local id="$1" cwd="$2" jsonl first
  jsonl=$(session_jsonl "$id" "$cwd")
  [[ -n "$jsonl" && "$(basename "$(dirname "$jsonl")")" == "$(encode_project_dir "$cwd")" ]] && { printf '%s' "$cwd"; return; }
  [[ -n "$jsonl" && -f "$jsonl" ]] || { printf '%s' "$cwd"; return; }
  first=$(grep -m1 -o '"cwd":"[^"]*"' "$jsonl" 2>/dev/null | head -1 | cut -d'"' -f4)
  if [[ -n "$first" && -d "$first" \
        && "$(encode_project_dir "$first")" == "$(basename "$(dirname "$jsonl")")" ]]; then
    printf '%s' "$first"; return
  fi
  printf '%s' "$cwd"
}

# Inner shell command to (re)launch a pane for (agent, id, cwd[, rc-name]).
# claude panes come up with `--remote-control` (see cockpit_rc_args); the optional
# 4th arg is the name shown in the Claude app — pass the session's title where you
# have it, else it falls back to the cwd basename. Codex is unaffected: `codex
# resume` resolves a rollout by uuid across the whole store, so its cwd is just
# where the work happens and carries no resolution meaning.
# The `orb` MCP server is attached PER INVOCATION, in argv, by cockpit-seed-exec — so it lives exactly as long
# as the process spawned with it. A resume rebuilt argv from scratch and dropped it, which is how an Orbital
# execution came back from a WSL reboot on 2026-08-18 with its ask AND declare channels gone while its spec
# file sat unread on disk: the session finished the work, could not say so, and left a stale
# `blocked-on-external` declaration standing over work that was done. Nothing announced the loss, because by
# design nothing watches for it (Orbital D-016/D-017).
#
# So the spec PATH rides the pane as @orb_server_file, is persisted with the layout, and is re-passed here. It
# is re-VALIDATED at resume rather than trusted: the file may have been rotated, removed or replaced since the
# spawn, and a spec that no longer holds is dropped silently — a session with no orb is the state we already
# have, whereas a bad --mcp-config takes the whole resume down with it.
cockpit_orb_resume_args() {   # agent  cwd  orb-server-file → argv fragment, %q-quoted for the bash -lc hop
  local agent="$1" cwd="$2" file="$3" spec value
  [[ -n "$file" ]] || return 0
  spec=$(cockpit_orb_read_spec "$file") || return 0
  if [[ "$agent" == codex ]]; then
    # Codex takes the server as -c assignments, not --mcp-config, and its trust value is cwd-derived.
    while IFS= read -r value; do printf ' -c %q' "$value"; done < <(cockpit_codex_execution_values "$cwd" "$spec")
  else
    printf ' --mcp-config %q' "$(jq -cn --argjson s "$spec" '{mcpServers:{orb:$s}}')"
  fi
}

agent_resume_inner() {
  local agent="$1" id="$2" cwd="$3" name="${4:-}" orb="${5:-}"
  case "$agent" in
    agy)   printf 'cd %q && exec agy --conversation %s' "$cwd" "$id";;
    codex) printf 'cd %q && exec codex%s%s resume %s' "$cwd" "$(cockpit_codex_launch_args "$cwd" "$orb")" "$(cockpit_orb_resume_args "$agent" "$cwd" "$orb")" "$id";;
    *)     cwd=$(claude_launch_cwd "$id" "$cwd")
           printf 'cd %q && exec claude --resume %s%s%s' "$cwd" "$id" "$(cockpit_rc_args "$name" "$cwd")" "$(cockpit_orb_resume_args "$agent" "$cwd" "$orb")";;
  esac
}

# The validated respawn-resume core shared by cockpit-account (switch binding, resume) and cockpit-restart
# (same binding, resume — e.g. to pick up a freshly released provider binary). $2 is the Claude account NAME
# to deliver (empty = default/primary); it is IGNORED for a codex pane, which has no such concept. Refuses
# (rc 1, pane untouched) before any kill: no resumable @agent, no @session_id, or (claude + named account)
# a token that no longer resolves. Reads the pane's own @cwd/@label/@orb_server_file — it always resumes
# THIS pane's tracked session, never a different one. On success, re-stamps identity exactly like
# cockpit-reboot does (cockpit_stamp_known_agent — clears @state/@hook_state/@hook_at, resets @born, sets
# @badge "starting") and then the same transient "rebooting" badge on top. Never touches @account/
# @account_mark itself — stamping the BINDING is the caller's job (cockpit-account does it before calling
# this; cockpit-restart never changes it at all).
#
# A non-empty $3 (cockpit-account) also MOVES a claude session's files into the account's own config folder,
# so a session started on one account can carry on under another. The move cannot happen before the kill —
# the old process is still writing — so it runs first thing in the new pane: `claude-profile move` waits for
# the old process to exit, then renames the files across. Which process that is has to be read here, BEFORE
# the kill: Claude drops its registry record the moment it is hung up, a second or two before its last write.
# If the move refuses, the pane stays open showing why, with nothing moved and nothing resumed.
cockpit_respawn_resume() {
  local pane="$1" account="${2:-}" move="${3:-}" tmux=${COCKPIT_TMUX:-"tmux -L cockpit"} TAB=$'\t' NIL='<nil>'
  local agent sid cwd label orb tok=""
  IFS="$TAB" read -r agent sid cwd label orb < <($tmux display -p -t "$pane" \
    -F "#{?@agent,#{@agent},$NIL}${TAB}#{?@session_id,#{@session_id},$NIL}${TAB}#{?@cwd,#{@cwd},$NIL}${TAB}#{?@label,#{@label},$NIL}${TAB}#{?@orb_server_file,#{@orb_server_file},$NIL}" 2>/dev/null)
  [[ "$agent" == "$NIL" ]] && agent=""; [[ "$sid" == "$NIL" ]] && sid=""
  [[ "$cwd" == "$NIL" ]] && cwd=""; [[ "$label" == "$NIL" ]] && label=""
  [[ "$orb" == "$NIL" ]] && orb=""

  case "$agent" in
    claude|codex|agy) ;;
    *) echo "cockpit_respawn_resume: pane $pane has no resumable agent ('${agent:-<untracked>}')" >&2; return 1;;
  esac
  [[ -n "$sid" ]] || { echo "cockpit_respawn_resume: pane $pane has no session id to resume" >&2; return 1; }

  if [[ "$agent" == codex ]]; then
    cockpit_codex_backend_ready "$orb" || return 1
  fi

  if [[ "$agent" == claude ]]; then
    if ! cockpit_profile_env "$account" "$sid" "$move"; then
      echo "cockpit_respawn_resume: account '${account:-default}' — $(cockpit_account_reason "$account" "$sid")" >&2
      return 1
    fi
  fi

  local inner; inner=$(agent_resume_inner "$agent" "$sid" "$cwd" "$label" "$orb")
  if [[ "$agent" == claude && -n "$move" ]]; then
    local holder held=""
    for holder in $("$COCKPIT_PROFILE_TOOL" --session "$sid" holders); do held+=" --holder $holder"; done
    inner="$(printf 'COCKPIT_ACCOUNTS_DIR=%q %q --account %q --session %q%s move && ' \
      "$COCKPIT_ACCOUNTS_DIR" "$COCKPIT_PROFILE_TOOL" "${account:-default}" "$sid" "$held")$inner"
  fi
  local cmd; cmd=$(cockpit_keep_pane_on_failure "$inner")
  if [[ "$agent" == claude ]]; then
    $tmux respawn-pane -k -t "$pane" "${PROFILE_ENV[@]}" "bash -lc $(printf %q "$(cockpit_profile_command "$cmd" "$agent")")" 2>/dev/null \
      || { echo "cockpit_respawn_resume: respawn failed" >&2; return 1; }
  else
    $tmux respawn-pane -k -t "$pane" "bash -lc $(printf %q "$(cockpit_profile_command "$cmd" "$agent")")" 2>/dev/null \
      || { echo "cockpit_respawn_resume: respawn failed" >&2; return 1; }
  fi

  cockpit_stamp_known_agent "$pane" "$sid" "$cwd" "$label" "$agent"
  $tmux set -p -t "$pane" @badge "rebooting"
  return 0
}

# Wrap a launch command so a FAILED start leaves the pane alive instead of
# taking the workspace down with it. tmux closes a pane when its command exits,
# and closes the WINDOW when that was its last pane — so one resume that exits
# immediately silently deletes a whole workspace, and the next poller autosave
# then erases it from the layout for good. There is no undo for that: the only
# record it ever existed is the snapshot that just got overwritten.
# A clean exit still closes the pane exactly as before; only failure is caught.
cockpit_keep_pane_on_failure() {
  local inner="$1"
  inner="${inner/exec claude/claude}"; inner="${inner/exec codex/codex}"; inner="${inner/exec agy/agy}"
  printf '%s; rc=$?; [ "$rc" = 0 ] || { printf "\\n\\033[31mcockpit: launch failed (exit %%s)\\033[0m — keeping this pane so the workspace survives.\\n" "$rc"; exec bash -l; }' "$inner"
}

# Offset queued Codex starts so a bulk restore does not make every process
# initialize the shared CODEX_HOME SQLite runtime at once.  $2 is the zero-based
# launch ordinal after the caller has put the visible workspace first.  The
# delay lives inside the pane command, so Cockpit can build and attach the whole
# grid immediately instead of blocking the restore loop between launches.
cockpit_stagger_agent_command() {
  local agent="$1" ordinal="$2" inner="$3"
  local interval="${COCKPIT_CODEX_STAGGER_SECS:-3}" delay notice
  [[ "$agent" == codex ]] || { printf '%s' "$inner"; return; }
  [[ "$interval" =~ ^[0-9]+$ ]] || interval=3
  [[ "$ordinal" =~ ^[0-9]+$ ]] || ordinal=0
  delay=$(( ordinal * interval ))
  (( delay > 0 )) || { printf '%s' "$inner"; return; }
  notice="cockpit: Codex startup queued for ${delay}s (shared-state stagger)"
  printf 'printf "%%s\\n" %q; sleep %d; %s' "$notice" "$delay" "$inner"
}

# Is a session already running? (don't double-resume). claude has a per-id
# process; codex's resumed process carries `resume <id>` in its argv too.
session_is_running_agent() {
  case "$1" in
    codex)
      [[ -n "$_CK_PS" ]] && { [[ "$_CK_PS" == *"resume $2"* ]]; return; }
      pgrep -f "resume $2" >/dev/null 2>&1;;
    agy)
      [[ -n "$_CK_PS" ]] && { [[ "$_CK_PS" == *"--conversation $2"* ]]; return; }
      pgrep -f -- "--conversation $2" >/dev/null 2>&1;;
    *)     session_is_running "$2";;
  esac
}

# Which agent owns a given session id? (for cockpit-send / related handoff)
agent_of_id() {
  [[ -n "$(codex_transcript "$1")" ]] && { echo codex; return; }
  [[ "$1" =~ ^[0-9a-fA-F-]{36}$ && -f "$AGY_HOME/conversations/$1.db" ]] && { echo agy; return; }
  echo claude
}

# Adopt a freshly-started session (no id up front) for a pane, per agent.
# claude: newest transcript under the cwd's project dir born after the pane.
# codex:  newest rollout overall born after the pane whose session_meta cwd matches.
cockpit_adopt_agent() {
  local agent="$1" cwd="$2" born="$3"
  if [[ "$agent" == agy ]]; then
    # Newest history.jsonl conversation for this workspace whose latest prompt is at/after the pane's birth.
    # (The hook usually stamps the id first; this covers a hook-less start.)
    [[ -f "$AGY_HOME/history.jsonl" ]] || return 0
    jq -rs --arg cwd "$cwd" --argjson born "$born" '
      map(select(.workspace == $cwd and .conversationId != null and ((.timestamp // 0) / 1000) >= $born))
      | sort_by(.timestamp) | last | .conversationId // empty' "$AGY_HOME/history.jsonl" 2>/dev/null
    return 0
  fi
  if [[ "$agent" == codex ]]; then
    local f meta started started_epoch
    while IFS= read -r f; do
      meta=$(head -1 "$f" 2>/dev/null)
      [[ "$(jq -r 'select(.type=="session_meta")|.payload.cwd // empty' <<<"$meta" 2>/dev/null)" == "$cwd" ]] || continue
      # Rollout mtime is activity, not birth: an older session updated after this pane started can otherwise win
      # the newest-file sort and be bound to two panes. When session_meta carries its creation timestamp, require
      # that timestamp to be at/after the pane birth; old rollouts without one retain the legacy mtime fallback.
      started=$(jq -r 'select(.type=="session_meta")|.timestamp // .payload.timestamp // empty' <<<"$meta" 2>/dev/null)
      if [[ -n "$started" ]]; then
        started_epoch=$(date -d "$started" +%s 2>/dev/null || echo 0)
        (( started_epoch >= born )) || continue
      fi
      basename "$f" | sed -E 's/.*-([0-9a-f-]{36})\.jsonl$/\1/'; return
    done < <(find "$CODEX_SESSIONS" -type f -name 'rollout-*.jsonl' -newermt "@$born" -printf '%T@\t%p\n' 2>/dev/null | sort -rn | cut -f2-)
    return 0
  fi
  cockpit_adopt "$cwd" "$born" "${4:-}"
}
