# Notch Agents

A Boring Notch extension that mirrors your Claude Code sessions in the notch.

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
token, which the hook reads from Boring Notch's settings. Nothing is written to
disk: sessions live in memory and are gone when Boring Notch quits.

## Set up

1. Build and install the extension (below), then open Boring Notch's
   **Settings → Extensions** and approve **Notch Agents**.
2. Put the hook on your `PATH`:

   ```sh
   ln -s "$PWD/examples/notch-agents/notch-agents-hook" ~/.local/bin/notch-agents-hook
   ```

3. Add the hooks in [`claude-hooks.json`](claude-hooks.json) to
   `~/.claude/settings.json` (for every project) or a project's
   `.claude/settings.json`. If the file already has a `"hooks"` object, add
   these events to it rather than replacing it. **Copy Claude Code Hooks** in
   the extension's settings copies the same JSON.
4. Start a new Claude Code session. Hooks load when a session starts.

The reporting hooks run in the background (`"async": true`), so Claude never
waits for them. Only `PermissionRequest`, the `AskUserQuestion` `PreToolUse`
hook and the `Stop --wait` hook wait, and only while a request is showing in
the notch.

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
| `POST /cancel` | `{"id"}` | withdraws a request |
| `GET /health` | none, no token | `{"ok":true}` |
