"""Verify project controls in both CLI modes against captured loopback requests.

    python3 packages/harness_cli/tool/pty_project_controls.py path/to/harness
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
from pty_models import Fixture, LineTerminal, ScreenTerminal, press, settle, submit


class Cli:
    def __init__(self, args, env, plain):
        self.plain = plain
        self.terminal = (LineTerminal if plain else ScreenTerminal)(args, env)
        try:
            self.ready()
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


def exercise(exe, base, fixture, plain):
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
        if not plain:
            press(cli.terminal, b"/")
            for ch in b"perm":
                press(cli.terminal, bytes([ch]))
            cli.see("/permissions")
            cli.terminal.send(b"\r")
        else:
            cli.send("/help")
            cli.see("/permissions")
            cli.ready()
            cli.send("/permissions")
        cli.see("Current tier: safe")
        cli.see("No active rules or grants.")
        cli.choose(line="2", keys=[b"2"])
        cli.see("Permission tier")
        cli.choose(line="3", keys=[b"3"])
        cli.see("Change permission tier to yolo?" if plain else "Allow writes and commands without asking?")
        cli.choose(line="n", keys=[b"\x1b"])
        cli.ready()
        cli.send("/permissions")
        cli.see("Current tier: safe")
        cli.choose(line="2", keys=[b"2"])
        cli.see("Permission tier")
        cli.choose(line="2", keys=[b"2"])
        cli.see("Change permission tier to semi_auto?")
        cli.choose(line="y", keys=[b"y"])
        cli.ready()
        cli.send("/permissions")
        cli.see("Current tier: semi_auto")
        cli.choose(line="2", keys=[b"2"])
        cli.see("Permission tier")
        cli.choose(line="1", keys=[b"1"])
        cli.see("Change permission tier to safe?")
        cli.choose(line="y", keys=[b"y"])
        cli.ready()
        result = wire(cli, "write permission fixture", tool=True, decision=("a", [b"2"]))
        assert (subdir / "allowed.txt").read_text() == "synthetic edit", result
        cli.send("/permissions")
        cli.see("workspace allow write_file" if plain else "session allow write_file")
        cli.choose(line="3", keys=[b"4"])
        cli.see("Revoke this permission?")
        cli.choose(line="n", keys=[b"\x1b"])
        cli.ready()
        cli.send("/permissions")
        cli.see("workspace allow write_file" if plain else "session allow write_file")
        cli.choose(line="3", keys=[b"4"])
        cli.see("Revoke this permission?")
        cli.choose(line="y", keys=[b"y"])
        cli.see("Revoked")
        cli.ready()
        cli.send("/permissions")
        cli.see("No active rules or grants.")
        cli.choose(line="q", keys=[b"\x1b"])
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
        cli.send("/tier yolo")  # Standard Skill consent remains required here.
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
    with tempfile.TemporaryDirectory(prefix="harness-project-pty-") as tmp:
        for plain in (True, False):
            base = Path(tmp) / ("plain" if plain else "tui")
            base.mkdir()
            fixture = Fixture(base / "http.jsonl")
            try:
                exercise(exe, base, fixture, plain)
            finally:
                try:
                    fixture.stop()
                except subprocess.TimeoutExpired:
                    fixture.process.terminate()
                    fixture.process.wait(timeout=10)
    print("Project controls PTY passed in plain and full-screen modes.")


if __name__ == "__main__":
    main()
