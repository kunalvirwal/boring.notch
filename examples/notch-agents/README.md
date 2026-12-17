# Notch Agents

A Boring Notch extension that mirrors your Claude Code sessions in the notch.

![Notch Agents: answering Claude's question from the notch, then Done](media/answer.gif)

- **Alerts in the closed notch**: "Allow Bash?" or "Question" when Claude needs
  you, "Done" when a session finishes, and a quiet "Working" while it runs.
- **Agents tab**: every session with its state and last message, and the
  waiting request with Allow / Deny or the answer options.
- **Conversation view** (⌘E or **Open**): drops down from the notch with all
  sessions on the left and the selected conversation on the right: your
  prompts, Claude's replies, the tools it ran, and the request waiting for you.

From the notch you can **approve or deny tool permissions**, **answer
Claude's multiple-choice questions** (or type your own answer), and **reply
when a turn ends on a question**, such as the Claude app's end-of-turn box
with its buttons.

**Message a running session** from the field under its conversation in the
drop-down, to steer it or add something it should know. Claude reads the
message after its current tool call, or, if the turn ends first, the `Stop`
hook hands it over and the turn goes on. Each message shows **Queued** (with
**Cancel**) until Claude has it, then **Sent from the notch**. If the turn is
held on a question, the field replies to it. An idle session takes no
messages: Claude Code can't start a turn from outside, so type in Claude.

![Sending a message to a running session from the drop-down](media/message.gif)

Claude Code can't type into a session that has finished, so for that last one
the `Stop` hook holds the session open while the question shows in the notch
(up to the wait setting). Your reply reaches Claude as its next instruction,
marked "The user replied from the notch". While it is held, the terminal or
app shows the session as still working; **Reply in Claude instead** releases
it at once. Turns that don't end on a question are never held.

## How it works

Claude Code runs `notch-agents-hook` for each hook event. The hook sends the
event, plus the last messages of the session's transcript, to the extension's
server on `127.0.0.1:47475`. For a permission request or a question, the hook
waits for your answer (up to **Wait for an answer** in settings, 120 s by
default) and returns it to Claude.

The hook never decides on its own. If Boring Notch isn't running, Agents is
switched off, something fails, or nobody answers in time, it prints nothing
and Claude asks in the terminal as usual. **Answer in terminal** in the notch
does the same at once.

The server accepts only programs on this Mac, refuses browsers, and needs the
token. Boring Notch writes the port and token to
`~/.config/boring-notch/notch-agents.json` (readable only by you), and the hook
reads them from there, so it never makes macOS ask about other apps' data.
Nothing else is written to disk: sessions live in memory and are gone when
Boring Notch quits.

## Set up

1. Build and install the extension (below), then open Boring Notch's
   **Settings → Extensions** and approve **Notch Agents**.
2. Put the hook on your `PATH`:

   ```sh
   ln -s "$PWD/examples/notch-agents/notch-agents-hook" ~/.local/bin/notch-agents-hook
   ```

3. Add the hooks in [`claude-hooks.json`](claude-hooks.json) to Claude Code's
   settings: `~/.claude/settings.json` for every project, or a project's
   `.claude/settings.json`. From the repository root, this merges them into
   `~/.claude/settings.json`, keeps your other settings and hooks, saves a
   backup as `settings.json.bak`, and is safe to run twice:

   ```sh
   python3 - <<'PY'
   import json, os, shutil
   path = os.path.expanduser("~/.claude/settings.json")
   new = json.load(open("examples/notch-agents/claude-hooks.json"))["hooks"]
   settings = json.load(open(path)) if os.path.exists(path) else {}
   if os.path.exists(path):
       shutil.copy(path, path + ".bak")
   hooks = settings.setdefault("hooks", {})
   for event, groups in new.items():
       existing = hooks.setdefault(event, [])
       existing.extend(g for g in groups if g not in existing)
   os.makedirs(os.path.dirname(path), exist_ok=True)
   with open(path, "w") as handle:
       json.dump(settings, handle, indent=2)
   print("Notch Agents hooks added to", path)
   PY
   ```

   Or merge by hand: if the file already has a `"hooks"` object, add each
   event's entries to it rather than replacing it. **Copy Claude Code Hooks**
   in the extension's settings copies the same JSON.
4. Start a new Claude Code session. Hooks load when a session starts.

What each hook does:

| Event | Hook | Why |
| --- | --- | --- |
| `SessionStart`, `UserPromptSubmit`, `PostToolUse`, `Notification`, `StopFailure`, `SessionEnd` | `notch-agents-hook` (async) | Reports what the session is doing; Claude never waits |
| `PreToolUse` | `notch-agents-hook` (async) | Reports the tool about to run |
| `PostToolUse`, `UserPromptSubmit` | `notch-agents-hook --inbox` | Hands Claude messages you sent from the notch; answers at once when there are none |
| `PreToolUse` with matcher `AskUserQuestion` | `notch-agents-hook --wait` | Shows Claude's question in the notch and returns your answer |
| `PermissionRequest` | `notch-agents-hook --wait` | Shows Allow / Deny in the notch |
| `Stop` | `notch-agents-hook` (async) and `notch-agents-hook --wait` | Marks the turn Done; hands over a message still queued, so the turn goes on; if the turn ended with a question, holds it briefly so you can reply from the notch |

The hook reads the port and token from `~/.config/boring-notch/notch-agents.json`,
so nothing else needs configuring. `NOTCH_AGENTS_TOKEN` and `NOTCH_AGENTS_PORT`
override it if set.

When you reinstall the extension from its ZIP, macOS may say
"dev.kunalvirwal.notch-agents.bnplugin Not Opened": click **Done** (not Move to
Bin), then see [local-release-extensions.md](../../docs/local-release-extensions.md).

The reporting hooks run in the background (`"async": true`), so Claude never
waits for them. Only `PermissionRequest`, the `AskUserQuestion` `PreToolUse`
hook and the `Stop --wait` hook wait, and only while a request is showing in
the notch. The `--inbox` hooks run in the foreground so their message reaches
Claude, but only ask the extension once and return (a few tens of
milliseconds per tool call).

## Build and test

```sh
bash examples/notch-agents/build.sh     # dist/dev.kunalvirwal.notch-agents.bnplugin + dist/NotchAgents.zip
bash examples/notch-agents/smoke.sh     # runs the real hook against the extension, plus renders
```

Sign with your certificate as for the webhook: `BN_SIGN_IDENTITY="Apple Development"`.

## Hook API

All endpoints take JSON and need `Authorization: Bearer <token>`.

| Endpoint | Body | Result |
| --- | --- | --- |
| `POST /event` | `event`, `session_id`, `cwd`, `title`, `prompt`, `tool_summary`, `last_assistant_message`, `message`, `notification_type`, `messages` (`id`, `role` user/assistant/tool, `text`, `ts`) | `{"ok":true}` |
| `POST /request` | `session_id`, `kind` (`permission` with `tool_name`, `tool_summary`, `tool_detail`; `question` with `questions`; or `reply` with `question`, `choices`) | `{"id", "waitSeconds"}` |
| `POST /wait` | `{"id"}`, answers within 25 s | `{"status":"pending"}` or `{"status":"decided","decision":"allow"/"deny"/"answer"/"reply"/"terminal", "message", "answers", "text"}` |
| `POST /inbox` | `{"session_id"}` | `{"messages": [...]}`: the messages queued for the session, handed over once |
| `POST /cancel` | `{"id"}` | withdraws a request |
| `GET /health` | none, no token | `{"ok":true}` |
