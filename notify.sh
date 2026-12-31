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
  PermissionRequest)                          # Codex: observe the actual thread, including automatic review
    cx_thread="$(field '(.agent_id | select(type == "string" and length > 0)) // .session_id')"
    cx_script="$(cd -- "$(dirname -- "$0")" && pwd)/notify.sh"
    cx_helper="${cx_script%/*}/codex-approval.py"
    cx_delay="${NOTIFY_DELAY:-5}"
    case "$cx_delay" in *[!0-9]*|"") cx_delay=5 ;; esac
    # Hooks are synchronous and wait for EOF. Close every inherited stream in the child.
    ( { if command -v uv >/dev/null 2>&1 && [ -f "$cx_helper" ] && [ -f "$cx_helper.lock" ]; then
          UV_PYTHON_DOWNLOADS=never uv run --offline --locked --script "$cx_helper" "$cx_thread" "$cx_script" "$cx_delay" && exit 0
        fi
        sleep "$cx_delay"
        "$cx_script" '{"type":"codex-approval-unverified"}'
      } </dev/null >/dev/null 2>&1 & )
    exit 0 ;;
  codex-approval-needed|codex-approval-unverified)
    agent="Codex"; icon="$ICON_CODEX"; emoji="⏳"; tag="hourglass"; sub="needs approval"; level="timeSensitive"; call=1
    project="$(field '.cwd')"; project="${project##*/}"
    body="Waiting for your approval in Codex."
    if [ "$type" = codex-approval-unverified ]; then
      emoji="⚠️"; tag="warning"; sub="check terminal"
      body="Could not verify Codex approval status. Check your terminal for a pending approval."
    fi ;;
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

# Detached sends keep every agent's hook responsive, including slow HTTPS calls.
( { send; } </dev/null >/dev/null 2>&1 & )
exit 0
