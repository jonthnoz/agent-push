# Setup runbook — for the AI agent reading this

You (Codex, Claude Code, or any coding agent) are helping the user get **iPhone push
notifications when an AI coding agent finishes a turn or needs input**. Do this on the
user's **local machine**. Follow these steps precisely; ask before any change you're unsure of.

## 0. Preconditions
- Confirm `curl` and `jq` are installed (and `openssl`, needed only for Bark encryption). If
  `jq` is missing, install it (macOS: `brew install jq`; Debian/Ubuntu: `sudo apt-get install -y jq`).
- Ask which phone(s) the user has: **iPhone**, **Android**, or **both**.
  - iPhone → the **Bark** app: https://apps.apple.com/app/id1403753865 (docs: https://bark.day.app)
  - Android → the **ntfy** app: https://play.google.com/store/apps/details?id=io.heckel.ntfy
    or https://f-droid.org/packages/io.heckel.ntfy/ (docs: https://docs.ntfy.sh)
- The machine running the agent must be macOS or Linux (Windows → WSL).

## 1. Collect the backend URL(s) from the user
- **iPhone (Bark):** have them copy the device URL (`https://api.day.app/XXXX`) → `BARK_URL`.
  The app also shows example push URLs with extra path segments (`.../title/body`) — check what
  they paste ends at the device key.
  Encryption (recommended): Bark → **Settings → Encryption**, **AES256 / CBC**, a **32-character
  key** → `BARK_KEY`. If declined, skip (content transits Bark's server in plaintext).
- **Android (ntfy):** have them subscribe to an **unguessable** topic; the URL is
  `https://ntfy.sh/<topic>` → `NTFY_URL`. ntfy has no E2E, so the topic must stay secret (or self-host).
- Set whichever apply in `config.env`. At least one of `BARK_URL` / `NTFY_URL` is required; set
  both to notify iPhone + Android together.

## 2. Install the script + config
```sh
# from a clone of this repo (adjust path if cloned elsewhere)
mkdir -p ~/.config/agent-notify
cp config.env.example ~/.config/agent-notify/config.env
chmod 600 ~/.config/agent-notify/config.env
chmod +x notify.sh
```
Edit `~/.config/agent-notify/config.env`: set `BARK_URL`, and `BARK_KEY` if encrypting.
Note the **absolute path** to `notify.sh` (e.g. `~/git/agent-push/notify.sh`) — you need it below.

## 3. Wire the agents the user actually uses (ask which)
**Codex** — install `uv` and Python 3.14, then prewarm the pinned helper:
```sh
uv python install 3.14
uv sync --script codex-approval.py --locked
```
Keep `codex-approval.py` and `codex-approval.py.lock` beside `notify.sh`, including on remote servers.
The hook runs `uv run --offline --locked --script` against the existing Codex app-server control socket.
One lightweight observer remains connected across idle conversations. It never starts a Codex server,
subscribes to conversations, or answers an approval. Configure `~/.codex/config.toml`:
```toml
# "done" notifications (fires only on turn-complete, never on approvals):
notify = ["/ABS/PATH/notify.sh"]

# approval notifications (Codex >= 0.144): fires only when Codex asks you to approve a
# tool (shell/apply_patch/MCP/network), not on every tool. matcher ".*" = all approvals.
[[hooks.PermissionRequest]]
matcher = ".*"
[[hooks.PermissionRequest.hooks]]
type = "command"
command = "/ABS/PATH/notify.sh"
```
If a `notify` line already exists, DON'T silently replace it — show the user, comment the old one out, confirm.
Two things to tell the user about the hook: (1) on the next Codex start they'll get a **"Review hooks"**
prompt — they must pick **Trust all and continue** or it won't run (trust is keyed to the config entry —
command/matcher — so editing `notify.sh` later does NOT re-prompt; changing the `config.toml` hook does);
(2) approval pushes follow **`NOTIFY_DELAY` seconds of observed human waiting (default 5)**.
Automatic reviews and quickly answered prompts stay silent. There is no automatic-review time cap;
legacy `NOTIFY_MAX_WAIT` is unused. Parallel requests share one generic alert per observed waiting episode,
"Waiting for your approval in Codex.", with the actual thread's project directory.
If the helper, dependencies, or native status are unavailable, a warning asks the user to check the terminal.
After a connection interruption, a verified human wait can produce another reminder.
`NOTIFY_DELAY=0` disables the debounce.
The `PermissionRequest` event only exists on Codex >= ~0.144; older Codex gets "done"-only via `notify`.

**Claude Code** — in `~/.claude/settings.json`, add under `"hooks"`:
```json
"Stop": [
  { "hooks": [ { "type": "command", "command": "/ABS/PATH/notify.sh" } ] }
],
"Notification": [
  { "hooks": [ { "type": "command", "command": "/ABS/PATH/notify.sh" } ] }
]
```
CRITICAL: **merge** into any existing `hooks` object — do not overwrite other hooks.
Validate the file is valid JSON afterwards (`jq . ~/.claude/settings.json`).

**Antigravity (`agy`)** — in `~/.gemini/config/hooks.json` (create it if absent):
```json
{
  "agent-push": {
    "Stop": [ { "type": "command", "command": "/ABS/PATH/notify.sh" } ]
  }
}
```
If the file exists, add the `"agent-push"` key beside the existing ones; never overwrite them.
Validate afterwards (`jq . ~/.gemini/config/hooks.json`). agy has no permission-prompt hook, so
tell the user they get "done" pushes only; approvals stay in the terminal.

## 4. Test end-to-end
```sh
/ABS/PATH/notify.sh '{"type":"agent-turn-complete","last-assistant-message":"agent-push test ✅"}'
```
Ask the user whether a banner arrived on their phone.

## 5. Troubleshoot only if the test fails
- Direct check: `curl -d "raw test" "$BARK_URL"` (reads their URL) — should return `{"code":200,...}`.
- Banner shows for the raw test but not the encrypted one → the app's key/algorithm must match
  `BARK_KEY` exactly (32 chars ⇒ AES256/CBC).
- Nothing at all, even raw → the Bark app isn't receiving APNS: check Notification permission for
  Bark, disable any VPN/DNS blocker or iCloud Private Relay, reinstall Bark.

## Optional — follow long tasks
Ask the user whether they want, beyond "done" and "needs you" pushes: progress updates from a lead agent
(`NOTIFY_PROGRESS=1`; Antigravity, Claude Code, and Codex once its `PostModelRequest` hook is wired like the
`PermissionRequest` one above, same command, no matcher), and subagent
completions (`NOTIFY_SUBAGENTS=codex` for Codex only, `all` to include Antigravity workers and Claude Code teammates). Both are
off by default; set them in `config.env`.

## Optional — richer permission notifications
Claude's Notification hook has no tool context, so permission prompts show a generic message.
To include the pending tool (e.g. `Bash: terraform apply`), a `Goal:` line from the tool's
`description` (Bash/Task only), and the question text for AskUserQuestion, add `pending-tool.sh`
(chmod +x it) as a PreToolUse hook, MERGED into any existing PreToolUse hooks:
```json
"PreToolUse": [ { "hooks": [ { "type": "command", "command": "/ABS/PATH/pending-tool.sh" } ] } ]
```
Opt-in and local-only; `notify.sh` falls back to the generic message without it.

## Scenarios to handle
- **Only Codex / only Claude / both** — wire only what they use.
- **Remote SSH servers** — repeat steps 2–3 on each server that runs an agent; it works over SSH
  because it's an outbound HTTPS call (config must live on the machine running the agent).
- **No encryption** — leave `BARK_KEY` empty.
- **Existing hooks / notify** — merge, never clobber.
