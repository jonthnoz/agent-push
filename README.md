# agent-push

A tiny shell bridge that sends a push notification to your phone when Codex or Claude Code
finishes a turn or needs your input.

Designed for walking away from your terminal: run an agent locally or on any remote machine,
put your phone in your pocket, and come back when it actually needs you.

Free. Uses standard Unix tools, with a small Python helper for Codex approval notifications.

- **iPhone** → [**Bark**](https://bark.day.app) (Apple APNs — reliable, with optional
  **end-to-end encryption**).
- **Android** → [**ntfy**](https://ntfy.sh) (no E2E; use a secret topic or self-host for privacy).
- Codex, Claude Code + Antigravity (`agy`)
- The agent's last message and project name are in the notification

Completed turns are regular notifications. Prompts that are still blocking the agent can be
time-sensitive and ring, so long-running sessions can be left unattended.

<p align="center">
  <img src="assets/lockscreen.webp" width="340"
       alt="iPhone lock screen showing a Codex turn-complete notification and a Claude needs-input notification">
</p>

`notify.sh` sends to whichever backend(s) you configure — set one, or both.

```mermaid
flowchart LR
  A["Codex / Claude Code<br/>(local or remote)"] -->|on finish / needs-input| B["notify.sh"]
  B -->|"HTTPS, AES-encrypted (optional)"| C["Bark"] -->|APNs| D["🔔 iPhone"]
  B -->|HTTPS| E["ntfy"] -->|push| F["🔔 Android"]
```

---

## Two ways to set it up

### ⚡ Let your agent do it (easiest)
Open this repo in **Codex** or **Claude Code** and say:

> "Set up agent-push for me."

The agent reads [`AGENTS.md`](AGENTS.md) (Claude reads [`CLAUDE.md`](CLAUDE.md)) and walks you
through it — it just needs your Bark URL and encryption key.

### 🔧 Manual (5 minutes)

**1. Set up your phone's push app** — [full walkthrough below](#the-app-side-what-to-paste-where)
- **iPhone** — install **Bark** ([App Store](https://apps.apple.com/app/id1403753865) ·
  [docs](https://bark.day.app)), copy the device URL it shows (`https://api.day.app/XXXX`).
  For privacy, enable encryption in Bark → **Settings → Encryption** (AES256 / CBC) with a
  **32-character key**.
- **Android** — install **ntfy** ([Play Store](https://play.google.com/store/apps/details?id=io.heckel.ntfy) ·
  [F-Droid](https://f-droid.org/packages/io.heckel.ntfy/) · [docs](https://docs.ntfy.sh)),
  subscribe to an **unguessable** topic; your URL is `https://ntfy.sh/<that-topic>`. (No E2E —
  keep the topic secret or self-host ntfy for privacy.)

**2. Install the script**
```sh
git clone https://github.com/jonthnoz/agent-push ~/git/agent-push
cd ~/git/agent-push
mkdir -p ~/.config/agent-notify
cp config.env.example ~/.config/agent-notify/config.env
chmod 600 ~/.config/agent-notify/config.env
chmod +x notify.sh
```

**3. Fill in `~/.config/agent-notify/config.env`** — set the backend(s) you use:
```sh
BARK_URL="https://api.day.app/XXXX"           # iPhone (empty if none)
BARK_KEY="your-32-char-encryption-key"        # optional E2E; empty = plaintext
NTFY_URL="https://ntfy.sh/your-secret-topic"  # Android (empty if none)
```

**4. Wire the agent(s) you use** (absolute path to `notify.sh`):

<details><summary><b>Codex</b> — <code>~/.codex/config.toml</code></summary>

```toml
# "done" notifications (fires only on turn-complete):
notify = ["/Users/you/git/agent-push/notify.sh"]

# approval notifications (Codex >= 0.144) — fires only when Codex asks you to approve
# a tool (shell/apply_patch/MCP/network), not on every tool. matcher ".*" = all approvals.
[[hooks.PermissionRequest]]
matcher = ".*"
[[hooks.PermissionRequest.hooks]]
type = "command"
command = "/Users/you/git/agent-push/notify.sh"
```

For approval notifications, install [uv](https://docs.astral.sh/uv/getting-started/installation/) and prewarm the helper beside `notify.sh`:
```sh
uv python install 3.14
uv sync --script codex-approval.py --locked
```
Keep `notify.sh`, `codex-approval.py`, and `codex-approval.py.lock` in the same directory.
The hook runs the pinned helper offline. One lightweight background observer stays connected to the existing
Codex app-server, including while its conversations are idle. It reads metadata and status broadcasts;
it never starts a Codex server, subscribes to conversations, or answers approvals.

On the next Codex start you'll get a **"Review hooks"** prompt — pick **Trust all and continue**
(re-prompts only if you change the hook's `config.toml` entry — command/matcher — not when you edit
`notify.sh`). A push follows **`NOTIFY_DELAY` seconds of human approval waiting (default 5)**.
Automatic reviews stay silent, even when they take longer than 30 seconds. Quickly answered prompts stay silent.
Parallel requests share one conversation alert per observed waiting episode: "Waiting for your approval in Codex."
The alert uses the thread's project directory, without guessing which tool remains pending.
Set `NOTIFY_DELAY=0` to alert as soon as a human wait is observed.
If the helper, dependencies, or native status are unavailable, a warning asks you to check the terminal.
A connection interruption can cause another reminder after the observer verifies a human wait again.
`NOTIFY_MAX_WAIT` no longer applies. Older Codex without the hooks system gets "done"-only via `notify`.
</details>

<details><summary><b>Claude Code</b> — <code>~/.claude/settings.json</code> (merge into existing <code>hooks</code>)</summary>

```json
"hooks": {
  "Stop": [
    { "hooks": [ { "type": "command", "command": "/Users/you/git/agent-push/notify.sh" } ] }
  ],
  "Notification": [
    { "hooks": [ { "type": "command", "command": "/Users/you/git/agent-push/notify.sh" } ] }
  ]
}
```
</details>

<details><summary><b>Antigravity (<code>agy</code>)</b> — <code>~/.gemini/config/hooks.json</code> (add next to existing entries)</summary>

```json
{
  "agent-push": {
    "Stop": [
      { "type": "command", "command": "/Users/you/git/agent-push/notify.sh" }
    ]
  }
}
```

You get a push when a turn ends, with the agent's last reply, or a ⚠️ push if it stopped on an
error or hit its token or invocation limit. Turns you cancel and pauses while background tasks still run stay quiet. agy has no hook
for permission prompts, so approvals show only in your terminal.
</details>

**5. Test**
```sh
./notify.sh '{"type":"agent-turn-complete","last-assistant-message":"agent-push test ✅"}'
```
A banner should land on your phone.

---

## The app side: what to paste where

**iPhone — Bark.** Install it from the App Store, open it, and allow notifications when prompted.
Skip that and every later step still works while nothing ever appears on the phone.

The app's main screen shows your device URL: `https://api.day.app/` followed by your device key.
That whole string is `BARK_URL`. One trap — Bark also displays *example* push URLs with extra path
segments appended (`.../some-title/some-body`) to demonstrate the API. Paste only up through the
device key, with nothing after it.

Encryption is optional; both are supported:

- **Plaintext** — leave `BARK_KEY` empty. Your notification text passes through Bark's server readable.
- **Encrypted** — set a key in Bark → **Settings → Encryption**, and paste that identical string
  into `BARK_KEY`. Bark's server sees only ciphertext.

If you encrypt, three things have to line up: the same key string on both sides, mode **CBC**, and
an algorithm matching the key's length — `notify.sh` derives the cipher from that length (16 chars
→ AES128, 24 → AES192, 32 → AES256), so a 32-character key with AES128 selected in the app won't
decrypt. You don't set an IV; `notify.sh` generates a random one per push and sends it alongside
the ciphertext.

**Android — ntfy.** Install it, tap **+**, and subscribe to a topic you name yourself. Make it
unguessable — `agent-push-9f3k2xQ7pLw`, not `agent-push`. ntfy has no end-to-end encryption, so the
topic name *is* the secret: anyone who guesses it receives your notifications. Your `NTFY_URL` is
`https://ntfy.sh/` plus that exact topic.

Both values go in `~/.config/agent-notify/config.env` — step 3 above.

**One thing that lives outside the config.** Blocked-on-you alerts only break through Focus if the
device allows it: Time Sensitive notifications enabled for Bark, and a Focus that permits them.
Without that, the pushes still arrive — silently.

---

## What you get

| Event | Notification | Alert |
|---|---|---|
| Codex turn complete | `Codex ✅ <project>` + last message | normal |
| Codex needs approval | `Codex ⏳ <project>` + the pending tool + `Goal:` | time-sensitive + rings |
| Claude Code finishes | `Claude ✅ <project>` + last message | normal |
| Claude Code needs input | `Claude ⏳ <project>` + the prompt | time-sensitive + rings |
| Antigravity finishes | `Antigravity ✅ <project>` + last message | normal |
| Progress update (opt-in) | `<Agent> 🔄 <project>` + the update | normal |

- **Icons**: OpenAI mark for Codex, Claude mark for Claude (override via `ICON_*`).
- **Grouping**: Bark notifications thread by project.
- **Blocked-on-you** events (approval / input) use `level=timeSensitive` (breaks through Focus)
  and `call=1` (rings ~30s) so you don't miss them.

> **Note — Codex approvals need the hook.** Codex's legacy `notify` fires only on turn
> completion, never on approvals ([openai/codex#11808](https://github.com/openai/codex/issues/11808)).
> Codex ≥ 0.144 adds a hooks system; the `PermissionRequest` hook above delivers approval
> pushes to your phone. Without it (or on older Codex) you get "done"-only, and approval
> prompts show only in your terminal / desktop banner.

## Optional: follow long tasks

By default you only hear about finished work and prompts that need you. Two settings in
`config.env` add more, both off by default:

- **`NOTIFY_PROGRESS=1`** sends the lead agent's progress updates, labeled 🔄 update: Antigravity and
  Claude Code while they wait on background work, and Codex's mid-turn messages once you add this hook
  to `~/.codex/config.toml` (Codex ≥ 0.172):
  ```toml
  [[hooks.PostModelRequest]]
  [[hooks.PostModelRequest.hooks]]
  type = "command"
  command = "/Users/you/git/agent-push/notify.sh"
  ```
- **`NOTIFY_SUBAGENTS=codex`** sends Codex subagent completions. **`all`** also sends Antigravity worker and Claude Code teammate completions.

## Optional: richer Claude permission prompts

Claude Code's `Notification` hook carries **no tool context** (verified — only a generic
`"Claude needs your permission"` message and a `notification_type`). Add the included
`pending-tool.sh` as a **`PreToolUse`** hook and the permission notification will name the
**actual pending call** instead of the generic text:

- the tool + its key arg — `Bash: terraform apply` · `Edit: src/main.rs` · `notion-search: meeting notes` (MCP names cleaned)
- a **`Goal:` line** from the tool's `description`, when it has one (Bash & Task only) — e.g. `Goal: Run the tests`
- for **AskUserQuestion**, the question text, labeled *needs input* rather than *needs approval*

Wire it in `~/.claude/settings.json` (merge into any existing `PreToolUse`):

```json
"PreToolUse": [
  { "hooks": [ { "type": "command", "command": "/abs/path/to/agent-push/pending-tool.sh" } ] }
]
```

Run `chmod +x pending-tool.sh` first. Entirely local (writes a temp file under
`~/.config/agent-notify/`), opt-in, and `notify.sh` falls back to the generic message without it.

## Requirements
**Required:** `curl` and `jq` — install `jq` with `brew install jq` or `sudo apt-get install -y jq`.

**Codex approvals:** `uv`, Python 3.14 or newer, and the adjacent `codex-approval.py` helper and lockfile.
Run `uv sync --script codex-approval.py --locked` before enabling the hook. The helper uses
Codex's existing local app-server control socket and warns if its status API is unavailable.

**Optional:** `openssl`, only when `BARK_KEY` is set.

macOS or Linux (Windows via WSL).

## Scenarios
- **Only Codex, only Claude, or both** — wire just what you use.
- **Remote servers over SSH** — repeat steps 3–4 on each machine that runs an agent. It works
  over SSH with nothing extra because it's a plain outbound HTTPS call.
- **Privacy** — *iOS:* with `BARK_KEY` set, the payload is AES-encrypted on your machine and
  only decrypted inside the Bark app (Bark's server sees ciphertext only); without a key it's
  plaintext. *Android:* ntfy has **no end-to-end encryption** — use an unguessable topic or
  self-host ntfy so nobody else can read it.
- **Both platforms at once** — set `BARK_URL` *and* `NTFY_URL`; every event is sent to both.

## Troubleshooting
- **Nothing arrives, even a raw `curl -d test "$BARK_URL"`** → the Bark app isn't getting APNS.
  Check Bark's notification permission, and disable any VPN, DNS blocker (Pi-hole/NextDNS), or
  iCloud Private Relay; reinstall Bark if needed.
- **Raw test works but encrypted doesn't** → the key/algorithm in the Bark app must match
  `BARK_KEY` exactly (32 chars ⇒ AES256 / CBC).
- **It arrives but stays silent** → blocked-on-you alerts only break through Focus if iOS is
  allowing **Time Sensitive Notifications** for Bark, and if the active Focus permits them.
- **No project name / message on Codex** → `notify.sh` takes the project from the event JSON's
  `cwd` (falling back to the working directory) and the message from the same payload; both
  populate in real runs.

## License
MIT — see [LICENSE](LICENSE).
