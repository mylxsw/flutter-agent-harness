"""Exercise the compiled harness in a real POSIX terminal."""
import fcntl
import os
import signal
from pathlib import Path
import pty
import json
import select
import struct
import subprocess
import sys
import tempfile
import termios
import time


def controlling_terminal():
    os.setsid()
    fcntl.ioctl(0, termios.TIOCSCTTY, 0)


def processes():
    table = subprocess.check_output(
        ["/bin/ps", "-A", "-ww", "-o", "pid=,ppid=,pgid=,stat=,comm=,args="],
        text=True, errors="replace",
    )
    for line in table.splitlines():
        fields = line.split(None, 5)
        if len(fields) == 6:
            pid, parent, group, state, name, args = fields
            yield int(pid), int(parent), int(group), state, Path(name).name, args


def wait_for_sleep(job):
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline:
        for pid, parent, group, state, name, args in processes():
            if (parent == job["pid"] or group == job["processGroup"]) and name == "sleep":
                if args.split()[-1:] == ["30"] and not state.startswith("Z"):
                    return pid
        time.sleep(0.05)
    raise AssertionError("The job never launched sleep 30")


def verify_cleanup(job, sleep_pid):
    deadline = time.monotonic() + 3
    while True:
        live = [
            (pid, state, name) for pid, _, group, state, name, _ in processes()
            if (pid in (job["pid"], sleep_pid) or group == job["processGroup"])
            and not state.startswith("Z")
        ]
        if not live:
            return
        if time.monotonic() >= deadline:
            raise AssertionError(f"Live processes after cancellation: {live}")
        time.sleep(0.05)


class Terminal:
    def __init__(self, args, env=None, stdout_path=None, *, columns=80):
        self.master, self.slave = pty.openpty()
        self.resize(columns)
        self.before = termios.tcgetattr(self.slave)
        self.output = bytearray()
        # Darwin revokes the slave when the session leader exits. Keep the
        # controlling shell alive until termios is checked, and acknowledge
        # through a pipe independent of the terminal foreground process group.
        read_fd, self.release_fd = os.pipe()
        command = (
            'set -m; ack="$1"; shift; "$@"; result=$?; '
            'printf "\\nHARNESS_SMOKE_EXIT_%s\\n" "$result"; '
            'IFS= read -r reply < "$ack"; exit "$result"'
        )
        shell_args = [f"/dev/fd/{read_fd}"]
        if stdout_path is not None:
            command = command.replace('"$@";', '"$@" > "$output";', 1)
            command = 'output="$1"; shift; ' + command
            shell_args.insert(0, str(stdout_path))
        try:
            self.process = subprocess.Popen(
                ["/bin/sh", "-c", command, "pty-smoke", *shell_args, *args],
                stdin=self.slave, stdout=self.slave, stderr=self.slave,
                preexec_fn=controlling_terminal, pass_fds=(read_fd,),
                env=dict(env or os.environ, TERM="xterm-256color"),
            )
        finally:
            os.close(read_fd)

    def resize(self, columns):
        fcntl.ioctl(self.slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, columns, 0, 0))

    def send(self, data):
        os.write(self.master, data)

    def drain(self, timeout):
        if select.select([self.master], [], [], timeout)[0]:
            self.output.extend(os.read(self.master, 65536))
            del self.output[:-131072]

    def await_event(self, store, kind, predicate):
        deadline = time.monotonic() + 20
        recent = []
        while time.monotonic() < deadline:
            for journal in store.glob("*/events.jsonl"):
                rows = [json.loads(line) for line in journal.read_bytes().split(b"\n")[:-1]]
                for row in rows:
                    if row["type"] == kind and predicate(row):
                        return row
                recent = [(r["type"], r.get("message"), r.get("status")) for r in rows[-8:]]
            # PTYs have bounded output queues. Keep consuming frames just as a
            # terminal emulator would while the agent is writing its journal.
            self.drain(0.05)
        raise AssertionError(f"Missing {kind}; recent events {recent}; terminal tail {self.output[-1200:]!r}")

    def expect(self, needle):
        deadline = time.monotonic() + 20
        while needle not in self.output:
            if time.monotonic() >= deadline:
                raise AssertionError(f"Missing {needle!r} in {self.output[-2000:]!r}")
            self.drain(0.1)
        end = self.output.index(needle) + len(needle)
        del self.output[:end]

    def close(self):
        os.close(self.release_fd)
        os.close(self.master)
        os.close(self.slave)
        if self.process.poll() is None:
            self.process.kill()
        self.process.wait(timeout=5)


def setup_env():
    env = {k: v for k, v in os.environ.items()
           if not k.endswith("_API_KEY") and k != "HARNESS_CONFIG"}
    env["HARNESS_LANG"] = "en"
    return env


def setup_termination(executable, directory):
    work = Path(directory, "setup-work")
    work.mkdir()
    for name, flags in (("init", ["init"]), ("plain first run", ["--plain"])):
        config = Path(directory, f"setup-{flags[0]}.json")
        terminal = Terminal([
            executable, *flags, "--workspace", str(work),
            "--store", str(Path(directory, "setup-store")), "--config", str(config),
        ], setup_env())
        try:
            terminal.expect(b"Choose [")
            assert not termios.tcgetattr(terminal.slave)[3] & termios.ICANON, name
            pid, = subprocess.check_output(
                ["pgrep", "-P", str(terminal.process.pid)], text=True,
            ).split()
            os.kill(int(pid), signal.SIGTERM)
            terminal.expect(b"HARNESS_SMOKE_EXIT_")
            assert termios.tcgetattr(terminal.slave) == terminal.before, name
            os.write(terminal.release_fd, b"verified\n")
            status = terminal.process.wait(timeout=15)
            assert status == 143, (name, status)
            assert not config.exists(), name
            print(f"PTY smoke: {name} restored the terminal and exited 143", flush=True)
        finally:
            terminal.close()


def first_run(executable, directory):
    """With no model configured, harness starts with setup. Session flags
    such as --permission-mode bypassPermissions must not end up in the saved configuration."""
    print("PTY smoke: first run", flush=True)
    work = Path(directory, "first-work")
    work.mkdir()
    config = Path(directory, "first.json")
    # The full-screen UI paints cell by cell; read it through the small
    # screen emulator of the model acceptance script.
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "packages/harness_cli/tool"))
    from pty_models import Fixture, ScreenTerminal, settle, type_slowly
    fixture = Fixture(Path(directory, "first-requests.jsonl"))
    terminal = ScreenTerminal([executable, "--workspace", str(work), "--store", directory + "/first-store",
                               "--config", str(config), "--permission-mode", "bypassPermissions"], setup_env())
    try:
        # Setup opens inside the full-screen UI, over the offline demo.
        terminal.see("Choose a connection")
        terminal.see("no model configured")
        settle(terminal, 0.3)
        terminal.send(b"8")  # Custom gateway.
        terminal.see("Base URL")
        type_slowly(terminal, fixture.url("/gw/v1"))
        terminal.send(b"\r")
        terminal.see("Protocol")
        terminal.send(b"\r")
        terminal.see("Connection name")
        type_slowly(terminal, "fixture")
        terminal.send(b"\r")
        terminal.see("API key for fixture")
        type_slowly(terminal, "gw-key")
        terminal.see("••••••")
        terminal.send(b"\r")
        terminal.see("Choose a model · fixture")
        terminal.send(b"\r")
        terminal.see("Default model: fixture/acme/coder-large")
        settle(terminal, 0.3)
        type_slowly(terminal, "/exit")
        terminal.send(b"\r")
        terminal.expect(b"HARNESS_SMOKE_EXIT_0")
        os.write(terminal.release_fd, b"verified\n")
        assert terminal.process.wait(timeout=15) == 0
    finally:
        terminal.close()
        fixture.stop()
    saved = json.loads(config.read_text())
    assert saved["defaultModel"] == "fixture/acme/coder-large", saved
    assert saved["connections"]["fixture"]["credential"]["key"] == "gw-key", saved
    assert '"permissionMode"' not in config.read_text(), saved


def pending_approval(executable, directory):
    """Killed while an approval is open: resuming in the same workspace asks
    again, and the call runs only on an explicit choice."""
    for plain in (False, True):
        print(f"PTY smoke: pending approval ({'plain' if plain else 'tui'})", flush=True)
        root = Path(directory, "pending-plain" if plain else "pending-tui")
        work = root / "work"
        work.mkdir(parents=True)
        store = root / "store"
        base = [executable, "--standalone", "--workspace", str(work), "--store", str(store),
                "--config", str(root / "config.json"), "--model", "scripted:test"]
        base += ["--plain"] if plain else []
        target = work / "sample.txt"
        terminal = Terminal(base)
        try:
            terminal.expect(b"you> " if plain else b"Describe a task")
            terminal.send(b"write sample.txt hello\r")
            first = terminal.await_event(store, "approvalRequested", lambda r: True)
            if plain:
                terminal.expect(b"approve> ")
            time.sleep(0.5)
            harness = subprocess.run(["pgrep", "-P", str(terminal.process.pid)],
                                     capture_output=True, text=True).stdout.split()
            assert harness, "harness process not found"
            for pid in harness:
                os.kill(int(pid), signal.SIGKILL)
            terminal.expect(b"HARNESS_SMOKE_EXIT_")
        finally:
            terminal.close()
        assert not target.exists(), "written before any decision"
        terminal = Terminal(base + ["-c"])
        try:
            terminal.await_event(store, "approvalRequested", lambda r: r["sequence"] > first["sequence"])
            if plain:
                terminal.expect(b"waiting for your approval")
                terminal.expect(b"approve> ")
            journal = next(store.glob("*/events.jsonl")).read_text()
            assert '"toolStarted"' not in journal, "ran on resume without a decision"
            assert not target.exists(), "written on resume without a decision"
            time.sleep(0.6)  # approval keys are armed after ui.approvalArmMs
            if plain:
                terminal.send(b"y\r")
                terminal.await_event(store, "toolFinished", lambda r: r.get("name") == "write_file")
                assert target.read_text() == "hello"
            else:
                terminal.send(b"3")
                time.sleep(0.3)
                terminal.send(b"\x1b")
                terminal.await_event(store, "approvalDecided", lambda r: r.get("approved") is False)
                terminal.await_event(store, "runFinished", lambda r: True)
                assert not target.exists(), "written after deny"
                journal = next(store.glob("*/events.jsonl")).read_text()
                assert '"grantRecorded"' not in journal and '"toolStarted"' not in journal
        finally:
            terminal.close()


def edit_workflow(executable, directory):
    """Review a batch, reject it, and review each revised write at the CLI."""
    from pty_models import Fixture, Screen, ScreenTerminal, settle, submit

    root = Path(directory)
    fixture = Fixture(root / "edit-requests.jsonl")
    try:
        for decision in ("reason", "empty", "escape", "plain"):
            print(f"PTY smoke: reject edit proposal ({decision})", flush=True)
            work = root / f"edits-{decision}"
            work.mkdir()
            store = root / f"store-{decision}"
            config = root / f"config-{decision}.json"
            config.write_text(json.dumps({
                "schemaVersion": 2, "defaultModel": "fixture/coder",
                "connections": {"fixture": {"baseUrl": fixture.url("/edits/v1"),
                                            "protocol": "openai", "noAuth": True,
                                            "discovery": "off"}},
                "ui": {"language": "en"},
            }))
            args = [executable, "--workspace", str(work), "--store", str(store),
                    "--config", str(config)]
            plain = decision == "plain"
            terminal = (Terminal(args + ["--plain"]) if plain else ScreenTerminal(args))
            try:
                if plain:
                    terminal.expect(b"you> ")
                    terminal.send(b"Prepare both files\r")
                    terminal.expect(b"Other proposed files")
                    terminal.expect(b"approve> ")
                    terminal.send(b"r\r")
                    terminal.expect(b"reason> ")
                    terminal.send(b"Keep both files independent.\r")
                else:
                    terminal.screen = Screen(cols=57)
                    terminal.resize(57)
                    terminal.see("Describe a task")
                    submit(terminal, "Prepare both files")
                    terminal.see("Other proposed files (1)")
                    terminal.see("second.txt")
                    terminal.see("3  Deny")
                    assert not list(work.iterdir())
                    # Inspect the active file diff and go back without deciding.
                    terminal.send(b"d")
                    terminal.see("scroll diff")
                    terminal.send(b"\x1b")
                    terminal.see("3  Deny")
                    settle(terminal, 0.45)
                    terminal.send(b"3")
                    terminal.see("What should it do instead?")
                    # The reason prompt has its own arming delay.
                    terminal.send(b"\r")
                    settle(terminal, 0.45)
                    assert "What should it do instead?" in terminal.screen.text()
                    if decision == "reason":
                        submit(terminal, "Keep both files independent.")
                    else:
                        terminal.send(b"\x1b" if decision == "escape" else b"\r")

                first = terminal.await_event(store, "approvalRequested",
                                             lambda r: "+revised first.txt" in r.get("diff", ""))
                assert not list(work.iterdir()), "a rejected proposal changed the workspace"
                events = read_events(store)
                denied = next(r for r in events if r["type"] == "approvalDecided")
                feedback = "Keep both files independent." if decision in ("reason", "plain") else None
                assert denied["approved"] is False and denied.get("feedback") == feedback, denied
                if feedback is None:
                    assert denied["reason"] == "userDeniedWithoutReason", denied
                skipped = next(r for r in events if r["type"] == "toolFinished"
                               and r["arguments"].get("path") == "second.txt")
                assert skipped["result"] == {"status": "skipped", "reason": "approvalDenied"}, skipped
                assert [r["toolCallId"] for r in events if r["type"] == "approvalRequested"] == [
                    denied["toolCallId"], first["toolCallId"],
                ]
                sent = fixture.chats()[-1]["body"]["messages"]
                results = [json.loads(m["content"]) for m in sent if m["role"] == "tool"]
                assert results[0]["status"] == "denied" and results[0].get("feedback") == feedback
                if feedback is None:
                    assert results[0]["reason"] == "userDeniedWithoutReason", results
                assert results[1]["reason"] == "approvalDenied"
                for path in ("first.txt", "second.txt"):
                    proposed = terminal.await_event(store, "approvalRequested",
                                                    lambda r: f"+revised {path}" in r.get("diff", ""))
                    assert not (work / path).exists()
                    if plain:
                        terminal.expect(b"approve> ")
                        terminal.send(b"y\r")
                    else:
                        settle(terminal, 0.45)
                        terminal.send(b"1")
                    terminal.await_event(store, "toolFinished", lambda r: r["toolCallId"] ==
                                         proposed["toolCallId"] and r["result"]["status"] == "ok")
                    assert (work / path).read_text() == f"revised {path}\n"
                terminal.await_event(store, "runFinished", lambda r: r["status"] == "completed")
                terminal.send(b"/exit\r")
                terminal.expect(b"HARNESS_SMOKE_EXIT_0")
            finally:
                terminal.close()
            if decision == "reason":
                resumed = ScreenTerminal(args + ["-c"])
                try:
                    resumed.see("Rejection reason")
                    submit(resumed, "Check history")
                    resumed.await_event(store, "runFinished",
                                        lambda r: r["sequence"] > first["sequence"]
                                        and sum(e["type"] == "runFinished" for e in read_events(store)) == 2)
                    history = fixture.chats()[-1]["body"]["messages"]
                    assert any(m["role"] == "tool" and feedback in m["content"] for m in history)
                    resumed.send(b"/exit\r")
                    resumed.expect(b"HARNESS_SMOKE_EXIT_0")
                finally:
                    resumed.close()
    finally:
        fixture.stop()


def read_events(store):
    return [json.loads(line) for journal in store.glob("*/events.jsonl")
            for line in journal.read_bytes().split(b"\n")[:-1]]


def steering_workflow(executable, directory):
    """Distinguish queued steering from the next model request's input."""
    from pty_models import ScreenTerminal, submit, type_slowly

    print("PTY smoke: steer during a running command", flush=True)
    work = Path(directory, "steer-work")
    work.mkdir()
    store = Path(directory, "steer-store")
    args = [executable, "--workspace", str(work), "--store", str(store),
            "--config", str(Path(directory, "steer-config.json")),
            "--model", "scripted:test", "--permission-mode", "bypassPermissions"]
    message = "Keep the old API."
    later = "A later steering line."
    terminal = ScreenTerminal(args)
    try:
        terminal.see("Describe a task")
        submit(terminal, "run sleep 8")
        job = terminal.await_event(store, "jobSpawned", lambda r: True)
        submit(terminal, message)
        terminal.see("Steering queued")
        submit(terminal, later)
        later_receipt = terminal.await_event(store, "inputReceived", lambda r: r["text"] == later)
        assert not any(r["type"] == "inputApplied" for r in read_events(store))
        applied = terminal.await_event(store, "inputApplied", lambda r: r["text"] == message)
        assert applied["runId"] == job["runId"]
        assert later_receipt["sequence"] < applied["sequence"]
        terminal.await_event(store, "inputApplied", lambda r: r["text"] == later)
        terminal.see("Steering delivered")
        terminal.await_event(store, "runFinished", lambda r: r["runId"] == job["runId"])
        assert sum(r["type"] == "runStarted" for r in read_events(store)) == 1
        terminal.send(b"/exit\r")
        terminal.expect(b"HARNESS_SMOKE_EXIT_0")
    finally:
        terminal.close()
    source = next(store.glob("*/events.jsonl"))
    source_bytes = source.read_bytes()
    resumed = ScreenTerminal(args + ["-c"])
    try:
        resumed.see("Steering delivered")
        resumed.see(message)
        resumed.see(later)
        submit(resumed, "/branch")
        resumed.see("Branch from message")
        type_slowly(resumed, f"{applied['sequence']} You {message}")
        resumed.send(b"\r")
        resumed.see("Existing changes on disk persist.")
        resumed.send(b"y")
        resumed.see("Opened branch session")
        branch = next(p for p in store.glob("*/events.jsonl") if p != source)
        assert source.read_bytes() == source_bytes
        assert later not in branch.read_text()
        submit(resumed, "/exit")
        resumed.expect(b"HARNESS_SMOKE_EXIT_0")
    finally:
        resumed.close()

    child = ScreenTerminal(args + ["--session", branch.parent.name])
    try:
        child.see("Steering delivered")
        child.see(message)
        assert later not in child.screen.text()
        submit(child, "/exit")
        child.expect(b"HARNESS_SMOKE_EXIT_0")
    finally:
        child.close()


def branch_workflow(executable, directory):
    """Branch an existing session from the message picker and reopen both IDs."""
    from pty_models import ScreenTerminal, settle, submit, type_slowly

    print("PTY smoke: branch history and keep workspace edits", flush=True)
    work = Path(directory, "branch-work")
    work.mkdir()
    store = work / ".local" / "share" / "flutter-agent-harness" / "store"
    args = [executable, "--workspace", str(work), "--store", str(store),
            "--config", str(Path(directory, "branch-config.json")),
            "--model", "scripted:test", "--permission-mode", "bypassPermissions"]

    def exit_cli(terminal):
        submit(terminal, "/exit")
        terminal.expect(b"HARNESS_SMOKE_EXIT_0")

    terminal = ScreenTerminal(args)
    try:
        terminal.see("Describe a task")
        submit(terminal, "/branch")
        terminal.see("No messages to branch from.")
        submit(terminal, "original prompt")
        terminal.see("You said: original prompt")
        submit(terminal, "write sample.txt persisted")
        terminal.await_event(store, "runFinished", lambda r: r.get("answer") != "You said: original prompt")
        exit_cli(terminal)
    finally:
        terminal.close()

    original = next(store.glob("*/events.jsonl"))
    original_bytes = original.read_bytes()
    selected = next(r["sequence"] for r in read_events(store) if r["type"] == "runStarted")
    sample = work / "sample.txt"
    assert sample.read_text() == "persisted"
    terminal = ScreenTerminal(args + ["--session", original.parent.name])
    try:
        terminal.see("write sample.txt persisted")
        submit(terminal, "/branch 999")
        terminal.see("Usage: /branch")
        for cancel in (b"\r", b"n", b"\x1b"):
            submit(terminal, "/branch")
            terminal.see("Branch from message")
            type_slowly(terminal, f"{selected} You original prompt")
            terminal.send(b"\r")
            terminal.see("Existing changes on disk persist.")
            terminal.see("❯ n  Cancel")
            terminal.send(cancel)
            settle(terminal, 0.3)
            assert list(store.glob("*/events.jsonl")) == [original]
        submit(terminal, "/branch")
        terminal.see("Branch from message")
        type_slowly(terminal, f"{selected} You original prompt")
        terminal.send(b"\r")
        terminal.see("Existing changes on disk persist.")
        terminal.send(b"\x1b[B")
        terminal.see("❯ y  Create branch")
        terminal.send(b"\r")
        terminal.see("Opened branch session")
        assert "write sample.txt persisted" not in terminal.screen.text()
        branch = next(p for p in store.glob("*/events.jsonl") if p != original)
        submit(terminal, "branch follow-up")
        terminal.see("You said: branch follow-up")
        exit_cli(terminal)
    finally:
        terminal.close()

    assert original.read_bytes() == original_bytes
    branch_rows = [json.loads(line) for line in branch.read_text().splitlines()]
    assert next(r["sourceSequence"] for r in branch_rows if r["type"] == "sessionBranched") == selected
    assert all(r["type"] != "modelResponded" or r["sequence"] > selected
               and r["runId"] != branch_rows[selected - 1]["runId"] for r in branch_rows)
    assert [r["message"] for r in branch_rows if r["type"] == "runStarted"] == [
        "original prompt", "branch follow-up",
    ]
    for journal, latest, absent in [
        (original, "write sample.txt persisted", "branch follow-up"),
        (branch, "branch follow-up", "write sample.txt persisted"),
    ]:
        terminal = ScreenTerminal(args + ["--session", journal.parent.name])
        try:
            terminal.see(latest)
            assert absent not in terminal.screen.text()
            assert sample.read_text() == "persisted"
            exit_cli(terminal)
        finally:
            terminal.close()


def memory_approval(executable, directory):
    print("PTY smoke: memory approval discards type-ahead", flush=True)
    work = Path(directory, "memory-work")
    work.mkdir()
    store = Path(directory, "memory-store")
    common = [executable, "--workspace", str(work), "--store", str(store),
              "--config", directory + "/memory-config.json"]
    subprocess.run(common + ["--plain", "--model", "scripted:test"],
                   input="hello\n/exit\n", text=True, capture_output=True,
                   check=True, timeout=15, env=setup_env())
    session, = store.glob("*/events.jsonl")
    args = common + ["memory", "remember", "--session", session.parent.name]
    terminal = Terminal(args, setup_env())
    try:
        terminal.expect(b"Enter memory text")
        terminal.send(b"queued approval canary\ry\r")
        terminal.expect(b"Approve memory remember")
        terminal.drain(0.2)
        assert b"HARNESS_SMOKE_EXIT_" not in terminal.output
        terminal.send(b"n\r")
        terminal.expect(b"HARNESS_SMOKE_EXIT_1")
        assert termios.tcgetattr(terminal.slave) == terminal.before
    finally:
        terminal.close()
    assert not list(store.glob("memory-v1/*/snapshot.json"))
    stdout_path = Path(directory, "memory-receipt.json")
    terminal = Terminal(args, setup_env(), stdout_path=stdout_path)
    try:
        terminal.expect(b"Enter memory text")
        terminal.send(b"fresh approval canary\r")
        terminal.expect(b"Approve memory remember")
        terminal.send(b"y\r")
        terminal.expect(b"HARNESS_SMOKE_EXIT_0")
        assert termios.tcgetattr(terminal.slave) == terminal.before
    finally:
        terminal.close()
    receipt = json.loads(stdout_path.read_text())
    assert receipt["status"] == "ok" and receipt["revision"] == 1
    snapshots = list(store.glob("memory-v1/*/snapshot.json"))
    assert len(snapshots) == 1
    assert "fresh approval canary" in snapshots[0].read_text()


def main(executable):
    with tempfile.TemporaryDirectory() as directory:
        work = Path(directory, "work")
        work.mkdir()
        base = [executable, "--workspace", str(work), "--store", directory + "/store",
                "--config", directory + "/config.json"]
        setup_termination(executable, directory)
        first_run(executable, directory)
        pending_approval(executable, directory)
        memory_approval(executable, directory)
        edit_workflow(executable, directory)
        steering_workflow(executable, directory)
        branch_workflow(executable, directory)
        for args, interactive in [
            (["init", "--provider", "openai", "--base-url", "http://127.0.0.1:1/v1", "--model", "test-model"], False),
            (["--model", "scripted:test", "--plain"], False),
            (["--model", "scripted:test"], True),
        ]:
            print(f"PTY smoke: {args}", flush=True)
            terminal = Terminal(base + args + (["--store", directory + "/interactive", "--permission-mode", "bypassPermissions"] if interactive else []),
                                setup_env() if args[0] == "init" else None)
            try:
                if args[0] == "init":
                    terminal.expect(b"API key for local")
                    terminal.send(b"smoke-fixture-key\r")
                    terminal.expect(b"Saved local/test-model")
                else:
                    terminal.expect(b"Describe a task" if interactive else b"you> ")
                    terminal.send(b"hello\r")
                    if interactive:
                        store = Path(directory, "interactive")
                        terminal.await_event(store, "runFinished", lambda r: r.get("answer") == "You said: hello")
                        terminal.send(b"\x1b[200~remember first\nsecond\x1b[201~\r")
                        terminal.await_event(store, "runStarted", lambda r: r.get("message") == "remember first\nsecond")
                        terminal.await_event(store, "runFinished", lambda r: r.get("answer") == "OK")
                        terminal.send(b"run sleep 30\r")
                        job = terminal.await_event(store, "jobSpawned", lambda r: True)
                        sleep_pid = wait_for_sleep(job)
                        terminal.send(b"\x03")
                        terminal.await_event(store, "runFinished", lambda r: r["status"] == "cancelled")
                        verify_cleanup(job, sleep_pid)
                        # Esc interrupts the same way as Ctrl+C.
                        terminal.send(b"run sleep 30\r")
                        job = terminal.await_event(store, "jobSpawned", lambda r: r.get("jobId") != job.get("jobId"))
                        sleep_pid = wait_for_sleep(job)
                        terminal.send(b"\x1b")
                        terminal.await_event(store, "runFinished", lambda r: r["status"] == "cancelled" and r.get("runId") == job.get("runId"))
                        verify_cleanup(job, sleep_pid)
                    else:
                        terminal.expect(b"You said: hello")
                    if interactive:
                        terminal.resize(56)
                        time.sleep(0.1)
                    terminal.send(b"/exit\r")
                    if interactive:
                        terminal.expect(b"\x1b[?1049l")
                        terminal.expect(b"Resume with: harness -c")
                terminal.expect(b"HARNESS_SMOKE_EXIT_0")
                after = termios.tcgetattr(terminal.slave)
                assert after == terminal.before, (args, terminal.before, after)
                os.write(terminal.release_fd, b"verified\n")
                assert terminal.process.wait(timeout=15) == 0
            finally:
                terminal.close()


if __name__ == "__main__":
    main(sys.argv[1])
