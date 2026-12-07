"""Verify project controls in both CLI modes against captured loopback requests.

    python3 packages/harness_cli/tool/pty_project_controls.py path/to/harness [--permissions-only]
"""
import json
import os
import signal
from pathlib import Path
import subprocess
import sys
import tempfile
import termios
from unicodedata import east_asian_width

sys.dont_write_bytecode = True
from pty_models import DOWN, UP, Fixture, LineTerminal, ScreenTerminal, press, see_row, settle, submit
from pty_smoke import processes, verify_cleanup, wait_for_sleep


ENTER, ESC, SHIFT_TAB = b"\r", b"\x1b", b"\x1b[Z"


def sandbox_verified(transcript):
    if "OS sandbox: seatbelt" in transcript or "OS sandbox: bubblewrap" in transcript:
        return True
    assert "OS sandbox unavailable." in transcript, transcript
    return False


def probe_cli_sandbox(args, env):
    flags = [] if "--plain" in args else ["--plain"]
    result = subprocess.run(
        [*args, *flags], input="/status\n/exit\n", text=True,
        capture_output=True, check=True, timeout=10,
        env={**env, "HARNESS_LANG": "en"},
    )
    return sandbox_verified(result.stdout)


class Cli:
    def __init__(self, args, env, plain, *, cols=None, ready=None):
        self.plain = plain
        self.sandbox_verified = probe_cli_sandbox(args, env)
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
        tier_labels = ["safe", "semi_auto", "YOLO"]
        ask, allow = ("询问", "允许") if zh else ("Ask", "Allow")
        sandboxed = allow if self.sandbox_verified else ask
        summaries = [
            f"{ask}/{ask}/{ask}",
            f"{sandboxed}/{ask}/{sandboxed}",
            f"{allow}/{allow}/{sandboxed}",
        ]
        title = "权限档" if zh else "Permission tier"
        legend = "写文件 / 直接执行 / 离线 Shell" if zh else "Writes / direct commands / offline shell"
        marker = f"● {tier_labels[current]}"
        prompt = f"{'选择' if zh else 'Choose'} [{current + 1}]: "
        if self.plain:
            self.see(title)
            self.see(legend)
            for label, summary in zip(tier_labels, summaries):
                self.see(f"{marker if label == tier_labels[current] else label}  {summary}")
            self.see(prompt)
            frame = self.terminal.everything.decode(errors="replace").rsplit(legend, 1)[1]
        else:
            self.see(title)
            for label, summary in zip(tier_labels, summaries):
                see_row(self.terminal, label, summary)
            see_row(self.terminal, "❯", marker)
            frame = self.terminal.screen.text()
            # The full-screen legend wraps at narrow terminal widths.
            assert legend in " ".join(frame.split()), frame
        rows = [row for row in frame.splitlines()
                if any(summary in row for summary in summaries)]
        assert len(rows) == len(tier_labels), rows
        cols = os.get_terminal_size(self.terminal.slave).columns
        for row, label, summary in zip(rows, tier_labels, summaries):
            assert label in row and summary in row, row
            assert sum(2 if east_asian_width(ch) in "WF" else 1 for ch in row) <= cols, row
        if capture and os.environ.get("HARNESS_PTY_EVIDENCE"):
            print(title, legend, *rows, sep="\n", flush=True)
            if self.plain:
                print(prompt, flush=True)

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
    args = [exe, "--store", str(store), "--config", str(config),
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
        assert any("file writes and commands ask by default" in row for row in help_rows), help_rows
        assert any("press Enter once" in row for row in help_rows), help_rows
        if plain:
            assert "Shift+Tab asks before switching to YOLO" in help_text
        else:
            assert any("confirm before entering YOLO" in row for row in help_rows), help_rows
        print(f"{mode} help:", *sorted(row.strip() for row in help_rows
                                      if "/permissions" in row or "before entering YOLO" in row
                                      or "file writes and commands ask by default" in row), sep="\n")
        cli.send("/permissions")
        cli.picker(0, capture=True)
        cli.keys(ENTER)  # Default Enter leaves safe selected.
        cli.ready()
        cli.send("/tier")
        cli.picker(0, capture=True)
        print(f"{mode}: default Enter kept safe; /tier opened the same picker", flush=True)
        cli.keys(DOWN, DOWN, ENTER)
        cli.see("Permission tier: yolo")  # One Enter, no confirmation.
        cli.ready()
        result = wire(cli, "run permission fixture", tool=True)
        command_file = subdir / "command.txt"
        assert result.get("exitCode") == 0 and command_file.exists(), result
        command_file.unlink()
        print(f"{mode}: next YOLO turn ran the fixture command without approval", flush=True)
        cli.send("/permissions")
        cli.picker(2, capture=True)
        cli.keys(UP, ESC)
        cli.ready()
        cli.send("/permissions")
        cli.picker(2)
        print(f"{mode}: YOLO applied with one Enter; Esc kept YOLO", flush=True)
        cli.keys(UP, ENTER)
        cli.see("Permission tier: semi_auto")
        cli.ready()

        if not plain:
            for keys in [(ENTER,), (ESC,), (b"n",)]:
                cli.keys(SHIFT_TAB)
                cli.see("Allow writes and direct commands without asking?")
                see_row(cli.terminal, "❯ n", "Keep current setting")
                cli.keys(*keys)
            cli.keys(SHIFT_TAB)
            cli.see("Allow writes and direct commands without asking?")
            cli.keys(DOWN)
            see_row(cli.terminal, "❯ y", "Confirm")
            cli.keys(ENTER)
            cli.send("/permissions")
            cli.picker(2)
            cli.keys(UP, UP, ENTER)
            cli.see("Permission tier: safe")
            print("full-screen: Shift+Tab confirmation passed", flush=True)

        for command in ("/permissions", "/tier"):
            cli.send(f'{command} "yolo"')
            cli.see("Permission tier: yolo")
            cli.ready()
            cli.send(command)
            cli.picker(2)
            cli.keys(ESC)
            cli.ready()
            cli.send(f"{command} invalid")
            cli.see("Choose --tier safe, semi_auto or yolo")
            cli.ready()
            cli.send(f"{command} safe")
            cli.see("Permission tier: safe")
            cli.ready()
            cli.send(command)
            cli.picker(0)
            cli.keys(ESC)
            cli.ready()
        print(f"{mode}: both commands directly set quoted YOLO and safe, and reject invalid modes")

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

        def open_saved_from_permissions():
            cli.send("/permissions")
            cli.see("Saved permissions")
            cli.choose(line="r", keys=[b"r"])

        for cancel in [(ENTER,), (ESC,), (b"n",), None]:
            if cancel == (b"n",) and not plain:
                cli.send("/rules list")
            else:
                open_saved_from_permissions()
            if plain:
                cli.see("workspace allow write_file")
                cli.see("allowed.txt")
            else:
                see_row(cli.terminal, "session", "write_file", "allowed.txt")
            cli.choose(line="1", keys=[b"r"])
            cli.see("Revoke this permission?")
            if plain:
                cli.see("Choose [N]: ")
            else:
                see_row(cli.terminal, "❯ n", "Keep current setting")
            if cancel == (b"n",) and plain:
                cli.send("n")
            else:
                cli.keys(*(cancel if cancel is not None else (DOWN, ENTER)))
            if cancel is None:
                cli.see("Revoked")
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
        cli.see("Permission tier: semi_auto")
        cli.ready()
        decision = None if cli.sandbox_verified else ("y", [b"1"])
        result = wire(cli, "write permission fixture", tool=True, decision=decision,
                      check_pending=lambda: absent(written))
        assert result["status"] == "ok" and written.read_text() == "synthetic edit", result
        wire(cli, "run permission fixture", tool=True, decision=deny,
             check_pending=lambda: absent(command_file))
        absent(command_file)
        result = wire(cli, "run permission fixture", tool=True, decision=("y", [b"1"]),
                      check_pending=lambda: absent(command_file))
        assert result.get("exitCode") == 0 and command_file.exists(), result
        print(f"{mode}: safe write/command approval, semi write/command policy and denial passed", flush=True)

        if permissions_only:
            cli.exit()
            return

        cli.send("/permissions safe")
        cli.see("Permission tier: safe")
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
        cli.send("/permissions yolo")  # Standard Skill consent remains required here.
        cli.ready()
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
            cli.keys(DOWN, DOWN)
            if not plain:
                see_row(cli.terminal, "❯", "YOLO")
            cli.keys(ESC)
            cli.see(ready)
            cli.send("/permissions")
            cli.picker(0, zh=zh)
            cli.keys(DOWN, DOWN, ENTER)
            cli.see("权限档：yolo" if zh else "Permission tier: yolo")
            cli.send("/permissions")
            cli.picker(2, zh=zh, capture=True)
            cli.keys(ESC)
            cli.see(ready)
            cli.exit()
            print("Current Enter and moved Esc kept safe; one Enter applied YOLO.", flush=True)
        finally:
            cli.close()


def piped_picker(exe, base):
    workspace = base / "piped-work"
    workspace.mkdir()
    env = {k: v for k, v in os.environ.items() if not k.startswith("HARNESS_")}
    result = subprocess.run(
        [exe, "--plain", "--model", "scripted:test", "--tier", "yolo", "--workspace", str(workspace),
         "--store", str(base / "piped-store"), "--config", str(base / "piped.json")],
        input="/permissions safe\n/tier\n/tier safe\n/permissions\n2\n2\ny\n/tier\n/exit\n", text=True,
        env={**env, "HARNESS_LANG": "en"}, capture_output=True, check=True, timeout=20,
    )
    write = "allow" if sandbox_verified(result.stdout) else "ask"
    expected = (
        "Usage: /permissions",
        "Tier: yolo (write: allow, exec: allow)",
        "Tier: safe (write: ask, exec: ask). Applies from the next message.",
        "Current tier: safe",
        "Change permission tier to semi_auto?",
        f"Tier: semi_auto (write: {write}, exec: ask)",
    )
    offset = 0
    for text in expected:
        found = result.stdout.find(text, offset)
        assert found >= 0, result.stdout
        offset = found + len(text)
    print("Piped input with --tier yolo:", *expected, sep="\n", flush=True)


def terminate_during_picker(exe, base, plain):
    workspace = base / "term-work"
    workspace.mkdir()
    store = base / "term-store"
    args = [
        exe, "--model", "scripted:test", "--tier", "semi_auto",
        "--workspace", str(workspace), "--store", str(store),
        "--config", str(base / "term.json"), *(["--plain"] if plain else []),
    ]
    env = {k: v for k, v in os.environ.items() if not k.startswith("HARNESS_")}
    cli = Cli(args, {**env, "HARNESS_LANG": "en"}, plain)
    job = sleep_pid = None
    try:
        cli.send("shell-bg sleep 30")
        if not cli.sandbox_verified:
            cli.see("approve> " if plain else "Allow once")
            settle(cli.terminal, 0.5)
            cli.choose(line="y", keys=[b"1"])
        job = cli.terminal.await_event(store, "jobSpawned", lambda row: row["background"])
        sleep_pid = wait_for_sleep(job)
        cli.terminal.await_event(store, "runFinished", lambda row: row["runId"] == job["runId"])
        cli.ready()
        cli.send("/permissions")
        cli.picker(1)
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
