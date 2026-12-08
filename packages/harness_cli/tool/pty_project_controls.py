"""Verify project controls in both CLI modes against captured loopback requests.

    python3 packages/harness_cli/tool/pty_project_controls.py path/to/harness [--permissions-only | --sandbox-only]
"""
import json
import os
import signal
from pathlib import Path
import subprocess
import sys
import tempfile
import termios
import time

sys.dont_write_bytecode = True
from pty_models import DOWN, UP, Fixture, LineTerminal, ScreenTerminal, press, see_row, settle, submit
from pty_smoke import processes, verify_cleanup, wait_for_sleep


ENTER, ESC, SHIFT_TAB = b"\r", b"\x1b", b"\x1b[Z"


class Cli:
    def __init__(self, args, env, plain, *, cols=None, ready=None):
        self.plain = plain
        self.terminal = (LineTerminal if plain else ScreenTerminal)(args, env)
        if cols is not None:
            if not plain:
                self.terminal.screen = type(self.terminal.screen)(cols=cols)
            self.terminal.resize(cols)
        try:
            if ready is None:
                self.ready()
            else:
                self.see(ready)
        except BaseException:
            self.terminal.close()
            raise

    def see(self, text):
        if self.plain:
            self.terminal.expect(text.encode())
        else:
            self.terminal.see(text)

    def ready(self):
        if self.plain:
            self.see("you> ")
        else:
            self.see("Describe a task")

    def send(self, text):
        if self.plain:
            self.terminal.send(text.encode() + b"\r")
        else:
            submit(self.terminal, text)

    def choose(self, *, line, keys):
        if self.plain:
            self.send(line)
        else:
            for key in keys:
                press(self.terminal, key)

    def keys(self, *keys):
        for key in keys:
            press(self.terminal, key)

    def picker(self, current, *, zh=False, capture=False):
        labels = ["default", "acceptEdits", "plan", "bypassPermissions"]
        title = "权限模式" if zh else "Permission mode"
        prompt = f"{'选择' if zh else 'Choose'} [{current + 1}]: "
        self.see(title)
        if self.plain:
            for index, label in enumerate(labels, 1):
                self.see(f"{index}. {label}")
            self.see(prompt)
            frame = self.terminal.everything.decode(errors="replace").rsplit(title, 1)[1]
        else:
            for label in labels:
                self.see(label)
            see_row(self.terminal, "❯", labels[current])
            frame = self.terminal.screen.text()
        if capture and os.environ.get("HARNESS_PTY_EVIDENCE"):
            print(title, frame, sep="\n", flush=True)

    def exit(self):
        self.send("/exit")
        self.terminal.expect(b"HARNESS_SMOKE_EXIT_0")

    def close(self):
        self.terminal.close()


def skill(base, name, yaml_description, body="SYNTHETIC_SKILL_BODY"):
    path = base / name / "SKILL.md"
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(f"---\nname: {name}\ndescription: {yaml_description}\n---\n{body}\n")


def make_workspace(base):
    project = base / "repo"
    subdir = project / "sub"
    home = base / "home"
    subdir.mkdir(parents=True)
    home.mkdir()
    subprocess.run(["git", "init", "-q", str(project)], check=True)
    subskills = subdir / ".agents/skills"
    root = project / ".agents/skills"
    user = home / ".agents/skills"
    skill(subskills, "folded", ">-\n  folded fixture\n  description", "GUL761_SKILL_APPROVED")
    skill(root, "lines", "|-\n  literal first\n  literal second")
    skill(root, "folded", "SHADOWED_BY_SUBDIR")
    skill(user, "folded", "SHADOWED_BY_PROJECT")
    skill(user, "lines", "SHADOWED_BY_ROOT")
    skill(user, "user-only", "'user fixture description'", "GUL761_SKILL_REJECTED")
    skill(subdir / "configured", "manual", "explicit fixture description")
    skill(subskills, "manual", "SHADOWED_BY_CONFIGURATION")
    skill(base / ".agents/skills", "outside", "OUT_OF_REPOSITORY")
    external = base / "external-skills"
    skill(external, "escape", "SYMLINK_TARGET")
    (subskills / "escape").symlink_to(external / "escape", target_is_directory=True)
    (subdir / "AGENTS.md").write_text("GUL761_AGENTS_CONTEXT\n")
    (project / "CLAUDE.md").write_text("GUL761_CLAUDE_CONTEXT\n")
    return project, subdir, home


def exercise(exe, base, fixture, plain, *, permissions_only=False):
    mode = "plain" if plain else "full-screen"
    print(f"{mode}: permission selection, confirmation, cancellation and revocation", flush=True)
    project, subdir, home = make_workspace(base)
    store = base / "store"
    config = base / "config.json"
    config.write_text(json.dumps({
        "schemaVersion": 2,
        "connections": {
            "fixture": {
                "protocol": "openai",
                "baseUrl": fixture.url("/project-controls/v1"),
                "apiKeyEnv": "FIXTURE_API_KEY",
                "stream": False,
                "discovery": "off",
            },
        },
        "ui": {"approvalArmMs": 0},
        "capabilities": {
            str(subdir.resolve()): {"skills": {"manual": "configured/manual"}},
        },
    }))
    editor = base / "fixture editor.py"
    editor.write_text(
        "import sys\nfrom pathlib import Path\n"
        "print('FIXTURE_EDITOR_READY', flush=True)\n"
        "Path(sys.argv[1]).write_text(input() + '\\n')\n"
    )
    env = {k: v for k, v in os.environ.items() if not k.startswith("HARNESS_")}
    env.update(HOME=str(home), HARNESS_LANG="en",
               VISUAL=f'"{sys.executable}" "{editor}"', FIXTURE_API_KEY="fixture-only")
    args = [exe, "--standalone", "--store", str(store), "--config", str(config),
            "--model", "fixture/check", *(["--plain"] if plain else [])]

    def open_cli(workspace):
        return Cli([*args, "--workspace", str(workspace)], env, plain)

    def wire(cli, message, *, tool=None, decision=None, check_pending=None):
        before = len(fixture.chats())
        earlier = {row["runId"] for row in runs(store, message)}
        cli.send(message)
        if decision:
            cli.see("approve> " if plain else "Allow once")
            if check_pending:
                check_pending()
            cli.choose(line=decision[0], keys=decision[1])
        if plain:
            cli.see("Fixture reply")
            cli.ready()
        else:
            cli.terminal.await_event(store, "runFinished",
                                     lambda row: row.get("runId") in {
                                         run["runId"] for run in runs(store, message)
                                         if run["runId"] not in earlier
                                     })
            settle(cli.terminal, 0.25)
        requests = fixture.chats()[before:]
        assert len(requests) == (2 if tool else 1), (message, len(requests))
        if tool:
            result = requests[-1]["body"]["messages"][-1]
            assert result["role"] == "tool", result
            return json.loads(result["content"])
        return requests[0]["body"]["messages"]

    cli = open_cli(subdir)
    try:
        if plain:
            # Plain uses the terminal's cooked-line editor and has no palette.
            # Submit "/" and check the error and command listing.
            cli.send("/")
            cli.see("Unknown command /.")
            cli.ready()
            cli.send("/help")
            cli.see("/permissions")
            cli.ready()
            help_text = cli.terminal.everything.decode(errors="replace")
            assert "/tier" not in help_text, help_text
            help_rows = help_text.splitlines()
        else:
            cli.keys(b"/")
            cli.see("/permissions")
            palette_rows = set()
            # The palette shows seven rows at a time. Visit every row.
            for _ in range(20):
                palette_rows.update(row.strip() for row in cli.terminal.screen.text().splitlines()
                                    if row.strip().lstrip("❯ ").startswith("/"))
                cli.keys(DOWN)
            assert any("/permissions " in row for row in palette_rows), palette_rows
            assert not any("/tier " in row for row in palette_rows), palette_rows
            print("Completion:", next(row for row in sorted(palette_rows, key=len, reverse=True)
                                      if "/permissions " in row))
            cli.keys(ESC)
            cli.send("/help")
            cli.see("scroll · Esc close")
            help_rows = set()
            for _ in range(7):
                help_rows.update(cli.terminal.screen.text().splitlines())
                cli.keys(b"\x1b[6~")
            assert any("/permissions" in row for row in help_rows), help_rows
            assert any("/mcp " in row and "Manage MCP servers" in row for row in help_rows), help_rows
            assert any("/exit " in row for row in help_rows), help_rows
            assert not any("/tier " in row for row in help_rows), help_rows
            cli.keys(ESC)
        assert any("default asks before file writes" in row for row in help_rows), help_rows

        cli.send("/permissions")
        cli.picker(0, capture=True)
        cli.keys(DOWN, ESC)
        cli.ready()
        cli.send("/permissions")
        cli.picker(0)
        cli.keys(DOWN, DOWN, DOWN, ENTER)
        cli.see("Permission mode: bypassPermissions")
        cli.ready()
        result = wire(cli, "run permission fixture", tool=True)
        command_file = subdir / "command.txt"
        assert result.get("exitCode") == 0 and command_file.exists(), result
        command_file.unlink()

        if not plain:
            for current in (0, 1, 2, 3):
                cli.keys(SHIFT_TAB)
                cli.send("/permissions")
                cli.picker(current)
                cli.keys(ESC)
            print("Full-screen Shift+Tab cycled all four modes.", flush=True)

        cli.send("/tier")
        cli.see("Unknown command /tier.")
        cli.ready()
        cli.send("/permissions acceptedits")
        cli.see("Choose --permission-mode")
        cli.ready()
        cli.send("/permissions plan")
        cli.see("Permission mode: plan")
        cli.ready()
        result = wire(cli, "run permission fixture", tool=True)
        assert result["status"] == "denied" and not command_file.exists(), result
        cli.send("/permissions default")
        cli.see("Permission mode: default")
        cli.ready()

        written = subdir / "allowed.txt"

        def absent(path):
            assert not path.exists(), path.name

        deny = ("n", [ESC])
        wire(cli, "write permission fixture", tool=True, decision=deny,
             check_pending=lambda: absent(written))
        absent(written)
        wire(cli, "run permission fixture", tool=True, decision=deny,
             check_pending=lambda: absent(command_file))
        absent(command_file)
        wire(cli, "write permission fixture", tool=True, decision=("a", [b"2"]),
             check_pending=lambda: absent(written))
        assert written.read_text() == "synthetic edit"
        result = wire(cli, "run permission fixture", tool=True, decision=("y", [b"1"]),
                      check_pending=lambda: absent(command_file))
        assert result.get("exitCode") == 0 and command_file.exists(), result
        command_file.unlink()

        if plain:
            saved = next(json.loads(line) for path in store.glob("policy/workspaces/*/rules.jsonl")
                         for line in path.read_text().splitlines()
                         if json.loads(line)["type"] == "ruleAdded")
            cli.send("/rules list")
            cli.see(saved["ruleId"])
            cli.ready()
            cli.send(f"/rules revoke {saved['ruleId']}")
            cli.see("Revoked")
            cli.ready()
        else:
            for keys in [(ENTER,), (ESC,), (b"n",), (DOWN, ENTER)]:
                cli.send("/rules list")
                see_row(cli.terminal, "session", "write_file", "allowed.txt")
                cli.keys(b"r")
                cli.see("Revoke this permission?")
                see_row(cli.terminal, "❯ n", "Keep current setting")
                cli.keys(*keys)
                cli.ready()
        cli.send("/rules list")
        cli.see("No active rules or grants." if plain else "No entries yet.")
        if not plain:
            cli.keys(ESC)
        cli.ready()
        print(f"{mode}: saved grant survived Enter, Esc and n; Down+Enter revoked it", flush=True)

        written.unlink()
        wire(cli, "write permission fixture", tool=True, decision=deny,
             check_pending=lambda: absent(written))
        absent(written)
        print(f"{mode}: revoked write grant asked again; denial left no file", flush=True)

        cli.send("/permissions")
        cli.picker(0)
        cli.keys(DOWN, ENTER)
        cli.see("Permission mode: acceptEdits")
        cli.ready()
        result = wire(cli, "write permission fixture", tool=True,
                      check_pending=lambda: absent(written))
        assert result["status"] == "ok" and written.read_text() == "synthetic edit", result
        wire(cli, "run permission fixture", tool=True, decision=deny,
             check_pending=lambda: absent(command_file))
        absent(command_file)
        result = wire(cli, "run permission fixture", tool=True, decision=("y", [b"1"]),
                      check_pending=lambda: absent(command_file))
        assert result.get("exitCode") == 0 and command_file.exists(), result
        print(f"{mode}: default and acceptEdits approval paths passed", flush=True)

        if permissions_only:
            cli.exit()
            return

        cli.send("/permissions default")
        cli.see("Permission mode: default")
        cli.ready()
        print(f"{mode}: Skills metadata, precedence, consent and request contents", flush=True)
        cli.send("/skills")
        cli.see("folded fixture description")
        cli.see("literal second")
        cli.see("user fixture description")
        cli.ready()
        catalog = wire(cli, "list fixture skills", tool=True)
        skills = {entry["name"]: entry for entry in catalog["skills"]}
        assert set(skills) == {"folded", "lines", "user-only", "manual"}, skills
        assert skills["folded"]["description"] == "folded fixture description", skills
        assert skills["folded"]["source"] == "project sub/.agents/skills", skills
        assert skills["lines"]["description"] == "literal first\nliteral second", skills
        assert skills["lines"]["source"] == "project .agents/skills", skills
        assert skills["user-only"]["source"] == "user ~/.agents/skills", skills
        assert skills["manual"]["source"] == "configured", skills
        assert skills["manual"]["description"] == "explicit fixture description", skills
        assert "SYNTHETIC_SKILL_BODY" not in json.dumps(catalog)
        wire(cli, "activate user-only", tool=True,
             decision=("n", [b"\x1b"]),
             check_pending=lambda: assert_absent(fixture, "GUL761_SKILL_REJECTED"))
        assert_absent(fixture, "GUL761_SKILL_REJECTED")
        result = wire(cli, "activate folded", tool=True, decision=("y", [b"1"]),
                      check_pending=lambda: assert_absent(fixture, "GUL761_SKILL_APPROVED"))
        assert result["trust"] == "untrusted" and "GUL761_SKILL_APPROVED" in result["instructions"], result

        print(f"{mode}: edit, inspect, refresh, delete and verify project memory via HTTP", flush=True)
        cli.send("/memory")
        cli.terminal.expect(b"FIXTURE_EDITOR_READY")
        cli.terminal.send(b"GUL761_MEMORY_FIRST\r")
        cli.see("Project memory refreshed.")
        cli.ready()
        cli.send("/memory show")
        cli.see("GUL761_MEMORY_FIRST")
        cli.ready()
        memory = next((store / "project-memory").glob("*/MEMORY.md"))
        assert memory.read_text().strip() == "GUL761_MEMORY_FIRST"
        assert_system(wire(cli, "memory before refresh"), "GUL761_MEMORY_FIRST", "GUL761_AGENTS_CONTEXT")
        memory.write_text("GUL761_MEMORY_SECOND\n")
        cli.send("/memory refresh")
        cli.see("Project memory refreshed.")
        cli.ready()
        assert_system(wire(cli, "memory after refresh"), "GUL761_MEMORY_SECOND",
                      "GUL761_AGENTS_CONTEXT", absent=("GUL761_MEMORY_FIRST",))
        cli.exit()
    finally:
        cli.close()

    cli = open_cli(project)
    try:
        assert_system(wire(cli, "same project new session"), "GUL761_MEMORY_SECOND", "GUL761_CLAUDE_CONTEXT",
                      absent=("GUL761_AGENTS_CONTEXT",))
        memory.unlink()
        cli.send("/memory reload")
        cli.see("No project memory loaded.")
        cli.ready()
        assert_system(wire(cli, "memory after deletion"), "GUL761_CLAUDE_CONTEXT",
                      absent=("GUL761_MEMORY_SECOND", "GUL761_MEMORY_FIRST"))
        cli.exit()
    finally:
        cli.close()

    memory.write_text("GUL761_MEMORY_ISOLATION\n")
    other = base / "different-project"
    other.mkdir()
    subprocess.run(["git", "init", "-q", str(other)], check=True)
    cli = open_cli(other)
    try:
        assert_system(wire(cli, "different project new session"),
                      absent=("GUL761_MEMORY_ISOLATION", "GUL761_CLAUDE_CONTEXT"))
        cli.exit()
    finally:
        cli.close()


def narrow_picker(exe, base, plain, cols):
    base = base / f"narrow-{cols}"
    workspace = base / "work"
    workspace.mkdir(parents=True)
    args = [exe, "--workspace", str(workspace), "--store", str(base / "store"),
            "--config", str(base / "config.json"), "--model", "scripted:test",
            *(["--plain"] if plain else [])]
    home = base / "home"
    home.mkdir()
    env = {k: v for k, v in os.environ.items() if not k.startswith("HARNESS_")}
    for lang in ("en", "zh"):
        zh = lang == "zh"
        env.update(HOME=str(home), HARNESS_LANG=lang)
        ready = "you> " if plain else "描述要做的事" if zh else "Describe a task"
        cli = Cli(args, env, plain, cols=cols, ready=ready)
        try:
            print(f"{'plain' if plain else 'full-screen'}: {lang}, {cols} columns", flush=True)
            cli.send("/permissions")
            cli.picker(0, zh=zh, capture=True)
            cli.keys(ENTER)
            cli.see(ready)
            cli.send("/permissions")
            cli.picker(0, zh=zh)
            cli.keys(DOWN, DOWN, DOWN)
            if not plain:
                see_row(cli.terminal, "❯", "bypassPermissions")
            cli.keys(ESC)
            cli.see(ready)
            cli.send("/permissions")
            cli.picker(0, zh=zh)
            cli.keys(DOWN, DOWN, DOWN, ENTER)
            cli.see("权限模式：bypassPermissions" if zh else "Permission mode: bypassPermissions")
            cli.send("/permissions")
            cli.picker(3, zh=zh, capture=True)
            cli.keys(ESC)
            cli.see(ready)
            cli.exit()
            print("Current Enter and moved Esc kept default; one Enter applied bypassPermissions.", flush=True)
        finally:
            cli.close()


def piped_picker(exe, base):
    workspace = base / "piped-work"
    workspace.mkdir()
    env = {k: v for k, v in os.environ.items() if not k.startswith("HARNESS_")}
    result = subprocess.run(
        [exe, "--plain", "--model", "scripted:test", "--permission-mode", "bypassPermissions", "--workspace", str(workspace),
         "--store", str(base / "piped-store"), "--config", str(base / "piped.json")],
        input="/permissions\n/tier\n/permissions plan\n/permissions\n/exit\n", text=True,
        env={**env, "HARNESS_LANG": "en"}, capture_output=True, check=True, timeout=20,
    )
    expected = (
        "Permission mode: bypassPermissions",
        "Unknown command /tier.",
        "Permission mode: plan",
        "Permission mode: plan",
    )
    offset = 0
    for text in expected:
        found = result.stdout.find(text, offset)
        assert found >= 0, result.stdout
        offset = found + len(text)
    print("Piped input with --permission-mode bypassPermissions:", *expected, sep="\n", flush=True)


def terminate_during_picker(exe, base, plain):
    workspace = base / "term-work"
    workspace.mkdir()
    store = base / "term-store"
    args = [
        exe, "--standalone", "--model", "scripted:test", "--permission-mode", "bypassPermissions",
        "--workspace", str(workspace), "--store", str(store),
        "--config", str(base / "term.json"), *(["--plain"] if plain else []),
    ]
    env = {k: v for k, v in os.environ.items() if not k.startswith("HARNESS_")}
    cli = Cli(args, {**env, "HARNESS_LANG": "en"}, plain)
    job = sleep_pid = None
    try:
        cli.send("shell-bg sleep 30")
        job = cli.terminal.await_event(store, "jobSpawned", lambda row: row["background"])
        sleep_pid = wait_for_sleep(job)
        cli.terminal.await_event(store, "runFinished", lambda row: row["runId"] == job["runId"])
        cli.ready()
        cli.send("/permissions")
        cli.picker(3)
        if plain:
            assert not cli.terminal.canonical(), "Expected the raw permissions picker"
        harness_pid, = [pid for pid, parent, *_ in processes()
                        if parent == cli.terminal.process.pid]
        os.kill(harness_pid, signal.SIGTERM)
        cli.terminal.expect(b"HARNESS_SMOKE_EXIT_143")
        assert termios.tcgetattr(cli.terminal.slave) == cli.terminal.before
        result = cli.terminal.await_event(
            store, "jobFinished", lambda row: row["jobId"] == job["jobId"],
        )
        assert result["status"] == "sessionClosed" and result["cleanup"]["remaining"] == 0, result
        verify_cleanup(job, sleep_pid)
        sleep_pid = None
        print(f"{'plain' if plain else 'full-screen'}: SIGTERM closed the permissions picker and reaped the job", flush=True)
    finally:
        if sleep_pid is not None:
            try:
                os.kill(sleep_pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
        cli.close()


def runs(store, message):
    for journal in store.glob("*/events.jsonl"):
        for line in journal.read_bytes().split(b"\n")[:-1]:
            row = json.loads(line)
            if row["type"] == "runStarted" and row.get("message") == message:
                yield row


def sandbox_footer(exe, base):
    if sys.platform != "darwin":
        print("Sandbox footer PTY skipped: requires macOS Seatbelt.")
        return
    workspace, store, home = (base / name for name in ("workspace", "store", "home"))
    workspace.mkdir(parents=True)
    home.mkdir()
    env = {key: value for key, value in os.environ.items() if not key.startswith("HARNESS_")}
    env.update(HOME=str(home), HARNESS_LANG="en")
    args = [exe, "--workspace", str(workspace), "--store", str(store),
            "--config", str(base / "config.json"), "--model", "scripted:test",
            "--permission-mode", "bypassPermissions"]

    def status(cli, label, state):
        reported = state["mechanism"] if state["available"] else "unavailable"
        cli.send("/status")
        cli.see(f"OS sandbox: {reported}")
        frame = cli.terminal.screen.text()
        footer = next(line for line in frame.splitlines() if "⇧Tab" in line)
        assert ("no sandbox" in footer) == (not state["available"]), frame
        print(f"{label}: daemon {state['mechanism']}, available={state['available']}")
        print(f"  /status: OS sandbox: {reported}\n  footer: {footer.strip()}", flush=True)

    def turn(cli, message, available):
        cli.send(message)
        cli.see(f"You said: {message}")
        started = cli.terminal.await_event(store, "runStarted", lambda row: row.get("message") == message)
        snapshot = cli.terminal.await_event(store, "configSnapshot", lambda row: row["runId"] == started["runId"])
        cli.ready()
        state = snapshot["command"]["osIsolation"]
        assert state["enabled"] and state["available"] == available, state
        assert state["mechanism"] == ("seatbelt" if available else "none"), state
        assert available or state["reason"] == "probeFailed", state
        assert snapshot["policy"]["permissionMode"] == "bypassPermissions", snapshot["policy"]
        if message == "failed probe":
            cli.see("OS sandbox unavailable. Continuing without it.")
        status(cli, message, state)
        return started["sessionId"], state

    try:
        cli = Cli([*args, "--sandbox"], env, False)
        try:
            session, _ = turn(cli, "active sandbox", True)
            workspace.chmod(0o500)
            turn(cli, "failed probe", False)
            turn(cli, "continuing fallback", False)
            workspace.chmod(0o700)
            resumed_session, recovered = turn(cli, "recovered sandbox", True)
            assert resumed_session == session
            # Give the second client a different local startup setting so its
            # footer must use the daemon snapshot to show active Seatbelt.
            follower = Cli([*args, "--no-sandbox", "--session", session], env, False)
            try:
                status(follower, "late attachment", recovered)
                follower.exit()
            finally:
                follower.close()
            cli.exit()
        finally:
            cli.close()
    finally:
        workspace.chmod(0o700)
        descriptor = store / "daemon.json"
        if descriptor.exists():
            subprocess.run([exe, "daemon", "stop", "--store", str(store)],
                           env=env, check=True, capture_output=True, timeout=10)
            deadline = time.monotonic() + 10
            while descriptor.exists():
                assert time.monotonic() < deadline, "Sandbox test daemon did not exit"
                time.sleep(0.05)
    print("Sandbox footer PTY passed across daemon transitions and late attachment.")


def assert_absent(fixture, marker):
    assert marker not in json.dumps(fixture.chats()), marker


def assert_system(messages, *present, absent=()):
    system = "\n".join(str(row["content"]) for row in messages
                       if row["role"] in ("system", "developer"))
    for marker in present:
        assert system.count(marker) == 1, (marker, system)
    for marker in absent:
        assert marker not in json.dumps(messages), marker


def main():
    exe = str(Path(sys.argv[1]).resolve())
    permissions_only = sys.argv[2:] == ["--permissions-only"]
    with tempfile.TemporaryDirectory(prefix="harness-project-pty-") as tmp:
        sandbox_footer(exe, Path(tmp) / "sandbox")
        if sys.argv[2:] == ["--sandbox-only"]:
            return
        for plain in (True, False):
            base = Path(tmp) / ("plain" if plain else "tui")
            base.mkdir()
            fixture = Fixture(base / "http.jsonl")
            try:
                exercise(exe, base, fixture, plain, permissions_only=permissions_only)
            finally:
                try:
                    fixture.stop()
                except subprocess.TimeoutExpired:
                    fixture.process.terminate()
                    fixture.process.wait(timeout=10)
            for cols in (40, 54):
                narrow_picker(exe, base, plain, cols)
            terminate_during_picker(exe, base, plain)
        piped_picker(exe, Path(tmp))
    scope = "Permission controls" if permissions_only else "Project controls"
    print(f"{scope} PTY passed in plain and full-screen modes.")


if __name__ == "__main__":
    main()
