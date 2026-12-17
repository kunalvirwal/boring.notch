#!/usr/bin/env python3
"""Plays a short, scripted Claude Code session through the real notch-agents-hook,
for recording the README GIF. Nothing runs: the sessions, tools and questions are
made up, and every answer you give in the notch only goes back to this script.

  python3 examples/notch-agents/demo.py

Start your screen recording (⌘⇧5, the notch area) first, then follow the cues
printed here. Needs Boring Notch running with the Agents extension on.
"""

import json
import os
import subprocess
import sys
import tempfile
import time
import uuid

HOOK = os.path.expanduser("~/.local/bin/notch-agents-hook")
ROOT = tempfile.mkdtemp(prefix="notch-demo-")
RUN = uuid.uuid4().hex[:8]


class Session:
    def __init__(self, project, title):
        self.id = f"demo-{project}-{RUN}"
        self.cwd = os.path.join(ROOT, project)
        os.makedirs(self.cwd, exist_ok=True)
        self.transcript = os.path.join(ROOT, f"{project}.jsonl")
        open(self.transcript, "w").close()
        self.write({"type": "custom-title", "customTitle": title})

    def write(self, entry):
        with open(self.transcript, "a") as handle:
            handle.write(json.dumps(entry) + "\n")

    def say(self, role, content):
        self.write({"type": role, "uuid": uuid.uuid4().hex, "timestamp": time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime()),
                    "message": {"role": role, "content": content}})

    def event(self, name, wait=False, **fields):
        payload = {"hook_event_name": name, "session_id": self.id, "cwd": self.cwd, "transcript_path": self.transcript}
        payload.update(fields)
        args = [sys.executable, HOOK] + (["--wait"] if wait else [])
        result = subprocess.run(args, input=json.dumps(payload), capture_output=True, text=True)
        return result.stdout.strip()


def cue(text):
    print(f"\n\033[1;33m▶ {text}\033[0m", flush=True)


def tool(session, name, tool_input, pause=1.5):
    session.say("assistant", [{"type": "tool_use", "id": "toolu_" + uuid.uuid4().hex[:12], "name": name, "input": tool_input}])
    session.event("PreToolUse", tool_name=name, tool_input=tool_input)
    time.sleep(pause)
    session.event("PostToolUse", tool_name=name, tool_input=tool_input)


def main():
    if not os.path.exists(HOOK):
        sys.exit(f"demo: {HOOK} not found; install the hook first (see README)")
    web = Session("webapp", "Fix the flaky login test")
    api = Session("api", "Add rate limiting")

    cue("Starting in 3 s: two sessions begin working. Keep the notch closed.")
    time.sleep(3)
    for session, prompt in ((web, "The login test fails about one run in five. Can you fix it?"),
                            (api, "Add rate limiting to the public endpoints")):
        session.event("SessionStart", source="startup")
        session.say("user", prompt)
        session.event("UserPromptSubmit", prompt=prompt)
    tool(api, "Read", {"file_path": "src/middleware/index.ts"}, 1)
    tool(web, "Read", {"file_path": "tests/login.spec.ts"}, 2)
    tool(web, "Grep", {"pattern": "waitFor", "path": "tests"}, 2)
    web.say("assistant", [{"type": "text", "text": "The test clicks Sign in before the form is ready. I'll wait for the button to be enabled, then run the suite."}])
    time.sleep(2)

    cue("A permission request appears. Open the notch, pick Allow with → and press ↩.")
    command = {"command": "npm test -- tests/login.spec.ts", "description": "Run the login tests"}
    web.say("assistant", [{"type": "tool_use", "id": "toolu_" + uuid.uuid4().hex[:12], "name": "Bash", "input": command}])
    answer = web.event("PermissionRequest", wait=True, tool_name="Bash", tool_input=command)
    print("  answered:", "allow" if '"allow"' in answer else answer or "in the terminal")
    web.event("PostToolUse", tool_name="Bash", tool_input=command)
    tool(api, "Edit", {"file_path": "src/middleware/rateLimit.ts"}, 1)
    time.sleep(2)

    cue("A question with three choices. Press ↓ to go through them (the card scrolls), then ↩.")
    questions = [{"question": "Where should the rate limits live?", "header": "Config", "multiSelect": False,
                  "options": [{"label": "Environment variables", "description": "Easy to change per deploy"},
                              {"label": "config/limits.json", "description": "Checked in with the code"},
                              {"label": "Hard-coded defaults", "description": "Simplest, least flexible"}]}]
    answer = api.event("PreToolUse", wait=True, tool_name="AskUserQuestion", tool_input={"questions": questions})
    print("  answered:", answer[:120] if answer else "in the terminal")
    tool(api, "Write", {"file_path": "config/limits.json"}, 2)
    time.sleep(1)

    cue("The webapp turn ends on a question. Pick \"Type a reply…\": the drop-down opens with the box focused. Type a reply and press ↩.")
    web.say("assistant", [{"type": "text", "text": "All 24 login tests pass now, five runs in a row."}])
    web.say("assistant", [{"type": "tool_use", "id": "toolu_" + uuid.uuid4().hex[:12], "name": "mcp__ccd_turn__wrap_up",
                           "input": {"recap": "The login test waits for the form before signing in; it passed five runs in a row.",
                                     "ask": "Should I also add a retry to the CI job?",
                                     "actions": [{"label": "Yes, add it"}, {"label": "No, leave CI"}]}}])
    web.event("Stop", last_assistant_message="Should I also add a retry to the CI job?")
    answer = web.event("Stop", wait=True, last_assistant_message="Should I also add a retry to the CI job?")
    print("  answered:", answer[:120] if answer else "in the terminal")

    cue("Both sessions finish: watch the Done alerts.")
    time.sleep(1)
    api.say("assistant", [{"type": "text", "text": "Rate limiting is on for all public endpoints, configured in config/limits.json."}])
    api.event("Stop", last_assistant_message="Rate limiting is on for all public endpoints.")
    time.sleep(4)
    web.say("assistant", [{"type": "text", "text": "Done: no CI changes."}])
    web.event("Stop", last_assistant_message="Done: no CI changes.")
    time.sleep(10)

    cue("Demo over: stop the recording. Cleaning up the demo sessions.")
    for session in (web, api):
        session.event("SessionEnd", reason="other")


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        print("\ndemo: stopped")
