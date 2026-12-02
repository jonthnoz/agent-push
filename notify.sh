#!/usr/bin/env bash
# agent-push: mobile push when Codex or Claude Code finishes a turn or needs input.
#   iOS                 -> Bark  (optional end-to-end AES encryption)
#   Android / anything  -> ntfy  (set NTFY_URL; no E2E — use a random topic or self-host)
# Set BARK_URL and/or NTFY_URL in the config. If both are set, both are notified.
#
#   Codex `notify`    -> the event JSON arrives as the last CLI argument.
#   Claude Code hooks -> the event JSON arrives on stdin (Stop, Notification).
#   Antigravity (agy) -> the event JSON arrives on stdin (Stop); camelCase keys.
#
# Requires: curl, jq (and openssl only when BARK_KEY is set).
set -euo pipefail

CONFIG="${AGENT_NOTIFY_CONFIG:-$HOME/.config/agent-notify/config.env}"
# shellcheck source=/dev/null
[ -f "$CONFIG" ] && . "$CONFIG"
if [ -z "${BARK_URL:-}" ] && [ -z "${NTFY_URL:-}" ]; then
  echo "agent-push: set BARK_URL (iOS) and/or NTFY_URL (Android) in $CONFIG" >&2
  exit 0
fi

# App icons shown in the notification (override in config.env for crisper logos).
ICON_CODEX="${ICON_CODEX:-https://www.google.com/s2/favicons?sz=128&domain=openai.com}"
ICON_CLAUDE="${ICON_CLAUDE:-https://www.google.com/s2/favicons?sz=128&domain=claude.ai}"
ICON_AGY="${ICON_AGY:-https://www.google.com/s2/favicons?sz=128&domain=antigravity.google}"

# --- read the event JSON: argv (Codex) or stdin (Claude Code) --------------
if [ "$#" -gt 0 ]; then payload="${!#}"; else payload="$(cat)"; fi
# `// empty` so a missing key yields "" rather than the string "null" (which is non-empty and
# would defeat every `[ -n "$x" ]` fallback below).
field() { printf '%s' "$payload" | jq -r "$1 // empty" 2>/dev/null || true; }

# Fallback only: the docs say Stop provides `last_assistant_message` directly. This reads
# the transcript for older Claude Code that lacks it — scoped to text since the last genuine
# user prompt so it can never surface a prior turn (worst case: empty -> "Finished.").
transcript_last_msg() {
  local tp; tp="$(field '.transcript_path')"
  [ -n "$tp" ] && [ -f "$tp" ] || return 0
  tail -n 400 "$tp" | jq -sr '
    reduce .[] as $e ([];
      if $e.type=="user" and (
           ($e.message.content|type)=="string"
           or (($e.message.content|type)=="array" and ([$e.message.content[].type]|index("tool_result")|not)))
      then []
      elif $e.type=="assistant" then . + [ $e.message.content[]? | select(.type=="text") | .text ]
      else . end)
    | last // empty' 2>/dev/null || true
}

# agy's Stop payload has no message text: take the last reply since the last user prompt.
agy_last_msg() {
  local tp; tp="$(field '.transcriptPath')"
  [ -n "$tp" ] && [ -f "$tp" ] || return 0
  tail -n 400 "$tp" | jq -sr '
    reduce .[] as $e ([];
      if $e.source=="USER_EXPLICIT" then []
      elif $e.type=="PLANNER_RESPONSE" and ($e.content|type)=="string" and ($e.content|length)>0
      then . + [$e.content]
      else . end)
    | last // empty' 2>/dev/null || true
}

# Summarize a tool payload (Codex PermissionRequest — same shape as Claude's PreToolUse):
# "Goal: <description>" on top when present, then "<Tool>: <command/arg>". Mirrors pending-tool.sh.
tool_summary() {
  printf '%s' "$payload" | jq -r '
    (.tool_name // "tool") as $raw
    | ( if ($raw|startswith("mcp__")) then ($raw|split("__")|last) else $raw end ) as $n
    | ( .tool_input.command // .tool_input.file_path // .tool_input.path // .tool_input.url // .tool_input.query
        // ([.tool_input | to_entries[] | select(.key != "description") | .value | select(type=="string")] | .[0] // "") ) as $d
    | ( .tool_input.description // "" ) as $why
    | ( if ($d|type)=="string" and ($d|length)>0 then "\($n): \(($d|gsub("\\s+";" "))[0:160])" else $n end ) as $what
    | if ($why|type)=="string" and ($why|length)>0 then "Goal: \(($why|gsub("\\s+";" "))[0:200])\n\($what)" else $what end' 2>/dev/null || true
}

# agy reuses Claude's event names, so its events are keyed "agy:<event>" (it alone sends hookEventName).
# Epoch nanoseconds, or "" where neither bash 5 nor GNU date offers sub-second time (macOS).
now_ns() {
  if [ -n "${EPOCHREALTIME:-}" ]; then printf '%s000' "${EPOCHREALTIME//[.,]/}"; return; fi
  local n; n="$(date +%s%N 2>/dev/null)"
  case "$n" in *[!0-9]*|"") ;; *) printf '%s' "$n" ;; esac
}

type="$(field 'if .hookEventName then "agy:" + .hookEventName else .type // .hook_event_name end')"
# Who sent it (lead or subagent) and whether the agent is done or still working in the background.
# Unknown stays lead/final, so the push goes out as before.
role=lead; phase=final; harness=""
case "$type" in
  agent-turn-complete)
    harness=codex; tid="$(field '."thread-id"')"; cx_sessions="${CODEX_HOME:-$HOME/.codex}/sessions"
    case "$tid" in *[!0-9a-f-]*|"") ;; *)
      if [ -d "$cx_sessions" ]; then
        tf="$(find "$cx_sessions" -name "*$tid.jsonl" 2>/dev/null | head -1)"
        # Unsaved threads are Codex's own side jobs (thread title, recap), except an ephemeral
        # session you started yourself (`codex exec --ephemeral`, `codex review`): client codex_exec.
        [ -n "$tf" ] || [ "$(field '.client')" = codex_exec ] || exit 0
        [ -n "$tf" ] && head -n1 "$tf" | jq -e '.payload.source.subagent? != null' >/dev/null 2>&1 && role=subagent
      fi ;;
    esac
    agent="Codex"; icon="$ICON_CODEX"; emoji="✅"; tag="white_check_mark"; sub="turn complete"; level="active"; call=0
    project="$(field '.cwd')"; project="${project##*/}"; [ -n "$project" ] || project="$(basename "$PWD" 2>/dev/null || true)"
    body="$(field '."last-assistant-message" // "Turn complete."')" ;;
  PermissionRequest)                          # Codex: about to ask you to approve a tool (hooks system)
    agent="Codex"; icon="$ICON_CODEX"; emoji="⏳"; tag="hourglass"; sub="needs approval"; level="timeSensitive"; call=1
    project="$(field '.cwd')"; project="${project##*/}"; [ -n "$project" ] || project="$(basename "$PWD" 2>/dev/null || true)"
    body="$(tool_summary)"; [ -n "$body" ] || body="Waiting for your approval."
    # delayed send: remember the session, moment and trace db, to check after the delay
    # whether this request was already resolved.
    pr_sid="$(field '.session_id')"; pr_ts="$(date +%s)"; pr_ns="$(now_ns)"
    # Exact prompt time when the clock has it. Otherwise whole seconds, rounded safely per check:
    # an answer must come after this second (an earlier answer can share it), a review may start in it.
    if [ -n "$pr_ns" ]; then
      pr_ts=$(( pr_ns / 1000000000 )); answered_after_ns=$pr_ns; review_from_ms=$(( pr_ns / 1000000 ))
    else
      answered_after_ns=$(( pr_ts * 1000000000 + 999999999 )); review_from_ms=$(( pr_ts * 1000 ))
    fi
    pr_db="$(ls -t "$HOME/.codex"/logs_*.sqlite 2>/dev/null | head -1 || true)"; delay_check=1 ;;
  PostModelRequest)                           # Codex hook: after each model response (progress, opt-in)
    [ "${NOTIFY_PROGRESS:-0}" = 1 ] || exit 0
    # Codex waits for this hook after every model response: hand the work to a background copy.
    [ -n "${AGENT_NOTIFY_BG:-}" ] || { AGENT_NOTIFY_BG=1 "$0" "$payload" </dev/null >/dev/null 2>&1 & exit 0; }
    [ "$(field '.kind')" = sampling ] && [ "$(field '.status')" = completed ] && [ -z "$(field '.agent_id')" ] || exit 0
    # Push the newest assistant message only when it is commentary not yet sent for this thread.
    cx_tp="$(field '.transcript_path')"; cx_thread="$(field '.thread_id')"
    case "$cx_thread" in *[!0-9a-f-]*|"") exit 0 ;; esac
    [ -f "$cx_tp" ] || exit 0
    cx_msg="$(tail -n 200 "$cx_tp" | jq -sc '[.[] | select(.type=="response_item" and .payload.type=="message"
      and .payload.role=="assistant")] | last | select(.payload.phase=="commentary")
      | {ts: .timestamp, text: (.payload.content | map(.text? // "") | join(""))}' 2>/dev/null || true)"
    [ -n "$cx_msg" ] || exit 0
    cx_ts="$(printf '%s' "$cx_msg" | jq -r .ts)"
    cx_state="${XDG_CACHE_HOME:-$HOME/.cache}/agent-notify/codex-progress-$cx_thread"
    [ "$cx_ts" \> "$(cat "$cx_state" 2>/dev/null || true)" ] || exit 0
    mkdir -p "${cx_state%/*}" && printf '%s' "$cx_ts" > "$cx_state"
    harness=codex; phase=interim
    agent="Codex"; icon="$ICON_CODEX"; emoji="🔄"; tag="arrows_counterclockwise"; sub="update"; level="active"; call=0
    project="$(field '.cwd')"; project="${project##*/}"
    body="$(printf '%s' "$cx_msg" | jq -r .text)" ;;
  *approval*)                                 # Codex legacy notify: never emits approvals (kept as a harmless fallback)
    agent="Codex"; icon="$ICON_CODEX"; emoji="⏳"; tag="hourglass"; sub="needs approval"; level="timeSensitive"; call=1
    project="$(field '.cwd')"; project="${project##*/}"; [ -n "$project" ] || project="$(basename "$PWD" 2>/dev/null || true)"
    body="$(field '."last-assistant-message" // "Waiting for your approval."')" ;;
  agy:Stop)                                   # Antigravity CLI: execution loop ended
    printf '{}\n'                             # agy reads a JSON object from stdout; {} lets it stop
    reason="$(field '.terminationReason')"
    [ "$reason" != USER_CANCELED ] || exit 0  # you cancelled it, so you're at the terminal
    harness=agy
    [ "$(field '.fullyIdle | tostring')" != false ] || phase=interim  # background tasks will wake it again
    agy_tp="$(field '.transcriptPath')"      # a worker's first record is a message from its lead
    [ -f "$agy_tp" ] && head -n1 "$agy_tp" \
      | jq -e '.type=="SYSTEM_MESSAGE" and ((.content // "") | test("sender=[0-9a-f-]{36}"))' >/dev/null 2>&1 \
      && role=subagent
    agent="Antigravity"; icon="$ICON_AGY"; emoji="✅"; tag="white_check_mark"; sub="done"; level="active"; call=0
    project="$(field '.cwd')"; project="${project##*/}"
    body="$(agy_last_msg)"; [ -n "$body" ] || body="Finished."
    if [ "$reason" = ERROR ]; then
      emoji="⚠️"; tag="warning"; sub="stopped on error"; body="$(field '.error // "Stopped on an error."')"
    fi
    case "$reason" in MAX_INVOCATIONS|MAX_FORCED_INVOCATIONS|MAX_TOKEN_BUDGET_EXCEEDED)
      emoji="⚠️"; tag="warning"; sub="stopped: limit reached" ;; esac ;;
  Stop)                                       # Claude Code: finished responding
    harness=claude
    # still working while background work runs; a monitor without a command is a subscription
    # (e.g. an artifact's live updates), not work that will finish
    [ "$(field '[.background_tasks[]? | select(.type != "monitor" or .command != null)] | length')" -gt 0 ] 2>/dev/null \
      && phase=interim
    cl_tp="$(field '.transcript_path')"         # an agent-team teammate's records name its team
    [ -f "$cl_tp" ] && [ -n "$(head -n 50 "$cl_tp" | jq -rs 'map(select(.cwd))[0].teamName // empty' 2>/dev/null)" ] \
      && role=subagent
    agent="Claude"; icon="$ICON_CLAUDE"; emoji="✅"; tag="white_check_mark"; sub="done"; level="active"; call=0
    project="$(field '.cwd')"; project="${project##*/}"
    body="$(field '.last_assistant_message')"        # authoritative field (per docs)
    [ -n "$body" ] || body="$(transcript_last_msg)"  # fallback for older Claude Code
    [ -n "$body" ] || body="Finished." ;;
  Notification)                               # Claude Code: permission or idle prompt
    agent="Claude"; icon="$ICON_CLAUDE"; emoji="⏳"; tag="hourglass"; sub="needs input"; level="timeSensitive"; call=1
    project="$(field '.cwd')"; project="${project##*/}"
    # .message is generic (no tool context, per docs); route on .notification_type (verified).
    body="$(field '.message // "Waiting for your input."')"
    ntype="$(field '.notification_type')"; perm=0
    case "$ntype" in
      permission_prompt) perm=1 ;;
      idle_prompt) exit 0 ;;                  # the Stop push already carried the reply
      agent_completed) emoji="✅"; tag="white_check_mark"; sub="done"; level="active"; call=0 ;;  # background agent finished
      "") case "$body" in                     # older Claude Code w/o notification_type
            *permission*) perm=1 ;;
            *"waiting for your input"*) exit 0 ;;
          esac ;;
    esac
    if [ "$perm" = 1 ]; then
      sub="needs approval"
      # optional PreToolUse hook (pending-tool.sh) stashes the pending tool so we can name it
      pend="$HOME/.config/agent-notify/pending-$(field '.session_id').txt"
      if [ -f "$pend" ]; then ptool="$(cat "$pend" 2>/dev/null || true)"; [ -n "$ptool" ] && body="$ptool"; fi
      # AskUserQuestion fires permission_prompt but is a question, not a command approval
      case "$body" in AskUserQuestion:*) sub="needs input" ;; esac
    fi ;;
  *)
    agent="Agent"; icon="$ICON_CODEX"; emoji="🔔"; tag="bell"; sub=""; level="active"; call=0
    project=""
    body="$(field '."last-assistant-message" // .message // "Notification"')" ;;
esac

# Opt-in (config.env): subagent completions and the lead's updates while it waits on background work.
if [ "$role" = subagent ]; then
  case "${NOTIFY_SUBAGENTS:-off}" in all) ;; codex) [ "$harness" = codex ] || exit 0 ;; *) exit 0 ;; esac
fi
if [ "$phase" = interim ]; then
  [ "${NOTIFY_PROGRESS:-0}" = 1 ] || exit 0
  emoji="🔄"; tag="arrows_counterclockwise"; sub="update"
fi

title="${agent} ${emoji}${project:+ ${project}}"
body="${body:0:500}"; [ -n "$body" ] || body="(no message)"
group="${project:-agents}"

to_hex() { printf %s "$1" | od -An -v -tx1 | tr -d ' \n'; }

# ---------------- Bark (iOS), optional AES E2E ----------------
send_bark() {
  local json
  json="$(jq -nc \
    --arg title "$title" --arg subtitle "$sub" --arg body "$body" \
    --arg group "$group" --arg icon "$icon" --arg level "$level" --arg call "$call" '
    {title:$title, subtitle:$subtitle, body:$body, group:$group, icon:$icon, level:$level}
    | with_entries(select(.value != ""))
    | if $call == "1" then . + {call:"1"} else . end')"

  if [ -n "${BARK_KEY:-}" ]; then
    local klen; klen=${#BARK_KEY}
    case "$klen" in
      16|24|32) : ;;
      *) curl -fsS --max-time 10 -H 'Content-Type: application/json' \
           -d "{\"title\":\"agent-push config error\",\"body\":\"BARK_KEY must be 16, 24, or 32 chars (got $klen)\"}" \
           "$BARK_URL" >/dev/null || true; return ;;
    esac
    local iv ct
    iv="$(openssl rand -hex 8)"
    ct="$(printf %s "$json" | openssl enc -"aes-$((klen * 8))-cbc" -K "$(to_hex "$BARK_KEY")" -iv "$(to_hex "$iv")" -a -A)"
    curl -fsS --max-time 10 --data-urlencode "ciphertext=$ct" --data-urlencode "iv=$iv" "$BARK_URL" >/dev/null || true
  else
    curl -fsS --max-time 10 -H 'Content-Type: application/json' -d "$json" "$BARK_URL" >/dev/null || true
  fi
}

# ---------------- ntfy (Android / cross-platform), no E2E ----------------
send_ntfy() {
  local prio; [ "$call" = 1 ] && prio=urgent || prio=default
  # positional params (not an array) so it's safe under `set -u` on bash 3.2 (macOS)
  set -- -H "Title: ${agent}${project:+ ${project}}" -H "Priority: ${prio}" \
         -H "Tags: ${tag}" -H "Icon: ${icon}" -d "${body}"
  [ -n "${NTFY_TOKEN:-}" ] && set -- -H "Authorization: Bearer ${NTFY_TOKEN}" "$@"
  curl -fsS --max-time 10 "$@" "$NTFY_URL" >/dev/null || true
}

send() { [ -n "${BARK_URL:-}" ] && send_bark; [ -n "${NTFY_URL:-}" ] && send_ntfy; return 0; }

# ---- Codex "approval already resolved?" checks ----
# Best-effort: when a signal is unavailable its check reports "unknown" and the push goes out,
# so a broken signal costs an extra ping, never a missed one.
_sql()    { sqlite3 -readonly -cmd '.timeout 200' "$pr_db" "$1" 2>/dev/null; }
_db_ok()  { [ -n "${pr_db:-}" ] && command -v sqlite3 >/dev/null 2>&1; }
_sid_ok() { case "${pr_sid:-}" in *[!0-9a-f-]*|"") return 1 ;; *) return 0 ;; esac; }  # SQL-safe

# Manual: you approved or denied (an ExecApproval submission on our session after the prompt).
approval_answered() {
  _db_ok && _sid_ok || return 1
  local n; n="$(_sql "SELECT count(*) FROM logs WHERE ts >= ${pr_ts:-0}
    AND ts * 1000000000 + ts_nanos > ${answered_after_ns:-0}
    AND target='codex_core::session::handlers'
    AND feedback_log_body LIKE '%Approval {%' AND feedback_log_body LIKE '%${pr_sid}%';")" || return 1
  [ "${n:-0}" -gt 0 ]
}
# Auto-review (guardian v2): the reviewer is a subagent thread whose rollout names our session as
# parent_thread_id; each review is a turn ending in a JSON verdict {"outcome":"allow"|...}.
# The hook runs before the review it could pre-empt, so this request's review is the earliest one
# that started at or after the prompt. Prints its state: allow | deny | pending | "" (not started).
guardian_verdict() {
  _sid_ok || return 0
  local f
  while IFS= read -r f; do
    head -n1 "$f" | jq -e --arg s "$pr_sid" \
      '.payload.parent_thread_id==$s and .payload.source.subagent.other=="guardian"' >/dev/null 2>&1 || continue
    tail -n 300 "$f" | jq -sc '
      def ms: (.timestamp // "") as $s
        | ($s | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601? // 0) * 1000
          + ((($s | capture("\\.(?<f>[0-9]+)Z$") | .f) // "0") + "00" | .[0:3] | tonumber);
      reduce .[] as $e ([];
        if $e.type=="event_msg" and $e.payload.type=="task_started"
        then . + [{start: ($e | ms), outcome: "pending"}]
        elif $e.type=="response_item" and $e.payload.role=="assistant" and length > 0
        then (($e.payload.content | map(.text? // empty) | join("") | fromjson? | .outcome) // null) as $o
             | if $o then .[-1].outcome = $o else . end
        else . end) | .[]' 2>/dev/null
  done < <(find "${CODEX_HOME:-$HOME/.codex}/sessions" -name '*.jsonl' -mmin -2 2>/dev/null) \
  | jq -sr --argjson t "${review_from_ms:-0}" 'map(select(.start >= $t)) | sort_by(.start) | first | .outcome // empty' \
      2>/dev/null || true
}

# Fire-and-forget in a detached child. Codex PermissionRequest hooks run synchronously AND
# Codex waits for the hook's stdout to reach EOF — so the child must redirect fd 0/1/2 OFF
# the inherited pipe (</dev/null >/dev/null 2>&1), else a slow send would block the approval
# prompt until it finishes. (`async` hook option is parsed but not supported by Codex yet.)
if [ "${delay_check:-0}" = 1 ]; then
  # Codex approvals only: poll until NOTIFY_DELAY (default 5s), then push unless this request was
  # resolved: you answered it, or the reviewer allowed it. While its review is still running, keep
  # waiting (capped at NOTIFY_MAX_WAIT) so a slow auto-approve resolves first.
  ( { deadline=$(( pr_ts + ${NOTIFY_DELAY:-5} )); hard=$(( pr_ts + ${NOTIFY_MAX_WAIT:-30} ))
      while : ; do
        verdict="$(guardian_verdict)"
        if [ "$verdict" = allow ] || approval_answered; then exit 0; fi
        now="$(date +%s)"
        if [ "$now" -ge "$deadline" ] && ! { [ "$verdict" = pending ] && [ "$now" -lt "$hard" ]; }; then break; fi
        sleep 1
      done
      send
    } </dev/null >/dev/null 2>&1 & )
else
  ( { send; } </dev/null >/dev/null 2>&1 & )
fi
exit 0
