"""Run the compiled handoff flow against a loopback model fixture.

    python3 packages/harness_cli/tool/pty_expert_handoff.py CANDIDATE BASELINE OUT
"""

import codecs
import json
import os
import re
import select
import subprocess
import sys
import tempfile
import termios
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

sys.dont_write_bytecode = True
from pty_models import LineTerminal, ScreenTerminal, settle, submit


class Recorder(ScreenTerminal):
    def __init__(self, args, env, columns, frames, origin):
        super().__init__(args, env, columns=columns)
        self.frames = frames
        self.origin = origin
        self.decoder = codecs.getincrementaldecoder("utf-8")()

    def send(self, data):
        self.frames.append([round(time.monotonic() - self.origin, 5), "i", data.decode("utf-8")])
        super().send(data)

    def drain(self, timeout):
        if select.select([self.master], [], [], timeout)[0]:
            data = os.read(self.master, 65536)
            self.output.extend(data)
            self.screen.feed(data)
            text = self.decoder.decode(data)
            if text:
                self.frames.append([round(time.monotonic() - self.origin, 5), "o", text])
            del self.output[:-131072]


def rows(root):
    for journal in root.rglob("events.jsonl"):
        committed, _, _ = journal.read_bytes().rpartition(b"\n")
        for row in committed.splitlines():
            yield json.loads(row)


def wait_for(terminal, predicate):
    deadline = time.monotonic() + 20
    while True:
        if value := predicate():
            return value
        if time.monotonic() >= deadline:
            raise AssertionError(terminal.screen.text())
        terminal.drain(0.1)


def stable_idle_frame(terminal, footer):
    def complete(screen):
        top, editor, bottom, status = screen.splitlines()[-4:]
        return (
            re.fullmatch(r" ╭─+╮", top)
            and re.fullmatch(
                r" │ ›  Describe a task or ask a question…"
                r"(?: +@ file · / commands · ! shell)? +│", editor
            )
            and re.fullmatch(r" ╰─+╯", bottom)
            and len(top) == len(editor) == len(bottom) == terminal.screen.cols - 1
            and re.fullmatch(footer, status)
            and not any(marker in screen for marker in (
                "Thinking ·", "Enter to steer", "interrupting…"
            ))
        )

    wait_for(terminal, lambda: complete(terminal.screen.text()))
    # Keep reading after the first complete match so a later differential
    # write cannot leave a stale permission label or corrupt the input box.
    settle(terminal, 0.35)
    screen = terminal.screen.text()
    assert complete(screen), screen
    return screen


def finish(terminal):
    finish_with_summary(terminal, b"HARNESS_SMOKE_EXIT_0")



def journal_evidence(store, path):
    fields = ("type", "at", "sequence", "sessionId", "runId", "requestId",
              "message", "toolCallId", "name", "status", "reason")
    path.write_text("".join(json.dumps({
        field: row[field] for field in fields if field in row
    }) + "\n" for row in rows(store)), encoding="utf-8")


def cancel_held_turn(terminal, store, requests, holds, fixture_origin, prompt, key, phases):
    before = len(requests)
    phase = {"message": prompt, "key": "Esc" if key == b"\x1b" else "Ctrl+C"}
    phases.append(phase)
    submit(terminal, prompt)
    phase["submitted_tui_ms"] = next(
        round(t * 1000, 2) for t, kind, data in reversed(terminal.frames)
        if kind == "i" and data == "\r"
    )
    wait_for(terminal, lambda: len(requests) > before and requests[before]["message"] == prompt)
    assert len(requests) == before + 1
    phase["provider_received_tui_ms"] = round(
        requests[before]["time_ms"] + (fixture_origin - terminal.origin) * 1000, 2
    )
    matches = [row for row in rows(store)
               if row["type"] == "runStarted" and row.get("message") == prompt]
    assert len(matches) == 1, matches
    phase["run_id"] = started = matches[0]["runId"]
    attrs = termios.tcgetattr(terminal.slave)
    phase["isig"] = bool(attrs[3] & termios.ISIG)
    phase["noflsh"] = bool(attrs[3] & termios.NOFLSH)
    phase["vintr_hex"] = attrs[6][termios.VINTR].hex()
    terminal.send(key)
    phase["cancel_key_tui_ms"] = round(terminal.frames[-1][0] * 1000, 2)
    try:
        cancelled = wait_for(terminal, lambda: next((
            row for row in rows(store) if row.get("runId") == started
            and row["type"] == "runFinished" and row.get("status") == "cancelled"
        ), None))
        phase["cancellation_sequence"] = cancelled["sequence"]
        phase["cancellation_observed_tui_ms"] = round(
            (time.monotonic() - terminal.origin) * 1000, 2
        )
        assert len(requests) == before + 1
        assert sum(row["type"] == "runFinished" and row.get("runId") == started
                   for row in rows(store)) == 1
    finally:
        holds[before].set()


def finish_with_summary(terminal, summary):
    terminal.send(b"/exit\r")
    terminal.expect(summary)
    if summary != b"HARNESS_SMOKE_EXIT_0":
        terminal.expect(b"HARNESS_SMOKE_EXIT_0")
    assert termios.tcgetattr(terminal.slave) == terminal.before
    os.write(terminal.release_fd, b"verified\n")
    assert terminal.process.wait(timeout=15) == 0


def verify_welcome(terminal, expected, forbidden, output):
    terminal.see("Describe a task or ask a question…")
    for marker in expected:
        terminal.see(marker)
    settle(terminal, 0.2)
    screen = terminal.screen.text()
    for marker in expected:
        assert marker in screen, (marker, screen)
    for marker in forbidden:
        assert marker not in screen, (marker, screen)
    output.write_text(screen, encoding="utf-8")


def auth_checks(args, config, env, root, out, requests):
    count = len(requests)
    for case in ("scripted", "missing", "configured"):
        settings = json.loads(config.read_text(encoding="utf-8"))
        settings["defaultModel"] = "scripted:test" if case == "scripted" else "fixture/primary"
        conn = settings["connections"]["fixture"]
        conn.pop("noAuth", None)
        conn["apiKeyEnv"] = "HANDOFF_FIXTURE_API_KEY"
        saved = root / f"auth-{case}.json"
        saved.write_text(json.dumps(settings), encoding="utf-8")
        saved.chmod(0o600)
        command = [str(saved) if arg == str(config) else arg for arg in args]
        command += ["--store", str(root / f"auth-store-{case}")]
        isolated = dict(env)
        if case == "configured":
            isolated["HANDOFF_FIXTURE_API_KEY"] = "fixture-auth-value"
        plain = subprocess.run([*command, "--plain"], input="/exit\n",
                               capture_output=True, text=True, env=isolated, timeout=20)
        assert plain.returncode == 0, plain.stderr
        assert ("API key required" in plain.stdout + plain.stderr) == (case == "missing")
        assert "fixture-auth-value" not in plain.stdout + plain.stderr
        (out / f"auth-plain-{case}.txt").write_text(plain.stdout + plain.stderr, encoding="utf-8")
        terminal = Recorder(command, isolated, 46, [], time.monotonic())
        try:
            model = "scripted/test" if case == "scripted" else "fixture/primary"
            expected = [model, "/connect"] if case == "missing" else [model]
            forbidden = ["fixture-auth-value"]
            if case != "missing":
                forbidden.extend(["/connect", "API key required"])
            verify_welcome(terminal, expected, forbidden, out / f"auth-tui-{case}.txt")
            finish(terminal)
        finally:
            terminal.close()
    assert len(requests) == count


def terminal_flow(args, env, store, columns, out, requests, holds, fixture_origin):
    frames = []
    origin = time.monotonic()
    args = [*args, "--store", str(store)]
    first = Recorder(args, env, columns, frames, origin)
    try:
        verify_welcome(first, ["fixture/primary"], ["API key required", "/connect"],
                       out / f"initial-{columns}.txt")
        submit(first, "edit: sentence")
        first.see("Reply from editor")
        first.see("Owner: editor")
        session = next(r["sessionId"] for r in rows(store) if r["type"] == "expertHandoff")
        submit(first, "first followup")
        wait_for(first, lambda: sum(r.get("status") == "completed" for r in rows(store)) == 2)
        assert [r["model"] for r in requests[-2:]] == ["editor", "editor"]
        finish_with_summary(first, b"(2 turns, 310 tokens)")
    finally:
        first.close()
    second = Recorder([*args, "--session", session], env, columns, frames, origin)
    phases = []
    try:
        verify_welcome(second, ["editor", "fixture/editor", "plan"],
                       ["fixture/primary", "API key required", "/connect", "default"],
                       out / f"resumed-{columns}.txt")
        plain = subprocess.run([*args, "--session", session, "--plain"], input="/exit\n",
                               capture_output=True, text=True, env=env, timeout=20)
        assert plain.returncode == 0, plain.stderr
        banner = plain.stdout + plain.stderr
        assert "owner      editor" in banner and "model      fixture/editor" in banner, banner
        assert "permissions plan" in banner and "API key required" not in banner, banner
        (out / f"resumed-plain-{columns}.txt").write_text(banner, encoding="utf-8")
        for prompt, key in [("hold escape", b"\x1b"), ("hold interrupt", b"\x03")]:
            cancel_held_turn(second, store, requests, holds, fixture_origin,
                             prompt, key, phases)
            stable_idle_frame(second, r" editor  ● plan /return(?: +.*)?")
            phases[-1]["idle_frame_tui_ms"] = round((time.monotonic() - origin) * 1000, 2)
        submit(second, "after reopen")
        second.see("Reply from editor")
        submit(second, "/return")
        second.see("Owner: primary")
        submit(second, "primary followup")
        second.see("Reply from primary")
        second.see("Describe a task or ask a question…")
        settle(second, 0.2)
        expected = "│ ›  Describe a task or ask a question"
        line, = [line.strip() for line in second.screen.text().splitlines() if expected in line]
        if columns == 46:
            assert line == "│ ›  Describe a task or ask a question…    │", line
        else:
            assert line == "│ ›  Describe a task or ask a question…   @ file · / commands · ! shell                          │", line
        assert [r["model"] for r in requests[-4:]] == ["editor", "editor", "editor", "primary"]
        assert sum(r["type"] == "expertReturned" for r in rows(store)) == 1
        assert sum(r.get("message") == "primary followup" for r in rows(store)) == 1
        (out / f"screen-{columns}.txt").write_text(second.screen.text(), encoding="utf-8")
        finish_with_summary(second, b"(6 turns,")
    finally:
        journal_evidence(store, out / f"handoff-{columns}-events.jsonl")
        (out / f"handoff-{columns}-cancel.json").write_text(
            json.dumps(phases, indent=2) + "\n", encoding="utf-8"
        )
        second.close()
        header = {"version": 2, "width": columns, "height": 24, "title": "Expert handoff"}
        (out / f"handoff-{columns}.cast").write_text(
            "\n".join(json.dumps(row, ensure_ascii=False) for row in [header, *frames]) + "\n",
            encoding="utf-8",
        )


def idle_revocation(args, env, config, store, columns, out, requests, holds, fixture_origin,
                    *, cancel_key=None):
    """Cancel an expert turn, then revoke while the same terminal is idle."""
    frames = []
    original = config.read_text(encoding="utf-8")
    start_requests = len(requests)
    terminal = Recorder([*args, "--store", str(store)], env, columns, frames, time.monotonic())
    key = cancel_key or (b"\x1b" if columns == 46 else b"\x03")
    phases = []
    try:
        terminal.see("Describe a task")
        submit(terminal, "edit: idle revocation")
        terminal.see("Reply from editor")
        cancel_held_turn(terminal, store, requests, holds, fixture_origin,
                         "hold before revocation", key, phases)
        screen = stable_idle_frame(terminal, r" editor  ● plan /return(?: +.*)?")
        (out / f"idle-cancelled-{columns}.txt").write_text(screen, encoding="utf-8")
        phases[-1]["idle_frame_tui_ms"] = round(
            (time.monotonic() - terminal.origin) * 1000, 2
        )
        before = len(requests)
        actions = sum(row["type"] == "toolStarted" for row in rows(store))
        settings = json.loads(original)
        if columns == 46:
            del settings["agents"]["editor"]
        else:
            # Keep the name and plan mode, while withdrawing a capability.
            # The previous definition temporarily admits history_search.
            settings["agents"]["editor"]["tools"] = []
        replacement = config.with_suffix(".next")
        replacement.write_text(json.dumps(settings), encoding="utf-8")
        replacement.chmod(0o600)
        replacement.replace(config)
        screen = stable_idle_frame(terminal, r" editor revoked /return /resolve-expert")
        assert screen.count("Expert authorization changed.") == 1, screen
        (out / f"idle-revoked-{columns}.txt").write_text(screen, encoding="utf-8")
        submit(terminal, "/agent")
        terminal.see("Model: Unavailable")
        assert "/resume-expert" not in terminal.screen.text()
        (out / f"idle-agent-{columns}.txt").write_text(terminal.screen.text(), encoding="utf-8")
        terminal.send(b"\x1b")
        wait_for(terminal, lambda: "Active agent" not in terminal.screen.text())
        submit(terminal, "/status")
        terminal.see("permission mode: revoked")
        assert "model: Unavailable" in terminal.screen.text()
        assert "/resume-expert" not in terminal.screen.text()
        (out / f"idle-status-{columns}.txt").write_text(terminal.screen.text(), encoding="utf-8")
        submit(terminal, "/resume-expert")
        terminal.see("unavailable in an agent session.")
        submit(terminal, "/resolve-expert")
        terminal.see("No unresolved expert effects.")
        submit(terminal, "/return")
        terminal.see("Owner: primary")
        assert before - start_requests == 2
        assert len(requests) == before
        assert sum(row["type"] == "toolStarted" for row in rows(store)) == actions == 0
        (out / f"revoked-{columns}.json").write_text(json.dumps({
            "change": "remove expert" if columns == 46 else "withdraw tool",
            "cancel_key": phases[-1]["key"],
            "requests_at_cancel": before - start_requests,
            "additional_requests": len(requests) - before,
            "additional_tool_calls": 0,
        }) + "\n", encoding="utf-8")
        finish(terminal)
    finally:
        journal_evidence(store, out / f"idle-revoked-{columns}-events.jsonl")
        (out / f"idle-revoked-{columns}-cancel.json").write_text(
            json.dumps(phases, indent=2) + "\n", encoding="utf-8"
        )
        terminal.close()
        config.write_text(original, encoding="utf-8")
        header = {"version": 2, "width": columns, "height": 24, "title": "Cancel and revoke an idle expert"}
        (out / f"idle-revoked-{columns}.cast").write_text(
            "\n".join(json.dumps(row, ensure_ascii=False) for row in [header, *frames]) + "\n",
            encoding="utf-8",
        )


def benchmark(args, env, store, expected, requests, origin):
    start = len(requests)
    samples = []
    receive_samples = []
    args = [*args, "--store", str(store)]
    session = None
    for text, model in zip(["edit: benchmark", "followup one", "followup two"], expected):
        selected = [] if session is None else ["--session", session]
        before = len(requests)
        begin = time.monotonic()
        run = subprocess.run([*args, *selected, "exec", text], env=env,
                             capture_output=True, text=True, timeout=20)
        elapsed = round((time.monotonic() - begin) * 1000, 2)
        assert run.returncode == 0, run.stderr
        assert f"Reply from {model}" in run.stdout, run.stdout
        if session is None:
            session, = [r["sessionId"] for r in rows(store)
                        if r["type"] == "sessionCreated" and "handoffParent" not in r]
        samples.append(elapsed)
        assert len(requests) == before + 1
        receive_samples.append(round(requests[before]["time_ms"] - (begin - origin) * 1000, 2))
    observed = requests[start:]
    assert [item["model"] for item in observed] == expected
    assert len({item["message"] for item in observed}) == 3
    return {"completed": len(samples), "requests": len(observed), "elapsed_ms": samples,
            "request_received_ms": receive_samples,
            "duplicate_requests": len(observed) - len(samples)}


def resident(args, env, store, expected, requests, origin):
    terminal = LineTerminal([*args, "--store", str(store), "--plain"], env)
    start = len(requests)
    samples, receive_samples = [], []
    try:
        terminal.expect(b"you> ")
        for text, model in zip(["edit: benchmark", "followup one", "followup two"], expected):
            before = len(requests)
            begin = time.monotonic()
            terminal.send(text.encode() + b"\r")
            terminal.expect(f"Reply from {model}".encode())
            terminal.expect(b"you> ")
            samples.append(round((time.monotonic() - begin) * 1000, 2))
            assert len(requests) == before + 1
            receive_samples.append(round(requests[before]["time_ms"] - (begin - origin) * 1000, 2))
        finish(terminal)
    finally:
        terminal.close()
    observed = requests[start:]
    assert [item["model"] for item in observed] == expected
    return {"completed": len(samples), "requests": len(observed), "elapsed_ms": samples,
            "request_received_ms": receive_samples,
            "duplicate_requests": len(observed) - len(samples)}


def recovery(candidate, fixture, out):
    """Discover and reconcile a revoked expert through the compiled TUI."""
    out = Path(out).resolve()
    out.mkdir(parents=True, exist_ok=True)
    fixture = Path(fixture).resolve()
    env = {key: value for key, value in os.environ.items()
           if not key.startswith("HARNESS_") and not key.endswith("_API_KEY")}
    env["HARNESS_LANG"] = "en"
    env["PATH"] = str(fixture.parent) + os.pathsep + env["PATH"]
    with tempfile.TemporaryDirectory(prefix="handoff-recovery-", dir="/tmp") as temporary:
        root = Path(temporary)
        workspace = root / "work"
        workspace.mkdir()
        (workspace / "note.txt").write_text("original", encoding="utf-8")
        store = root / "store"
        config = root / "config.json"
        settings = {
            "schemaVersion": 2,
            "defaultModel": "scripted:test",
            "agents": {"editor": {
                "model": "scripted:test", "instructions": "Inspect the request.",
                "tools": ["capability_discover", "mcp_discover", "mcp_invoke"],
                "mcp": ["unknown"],
            }},
            "expertRoutes": {"editor": ["mcp list unknown"]},
            "capabilities": {str(workspace.resolve()): {"mcp": {
                "unknown": {"executable": fixture.name, "args": ["unknown"]},
            }}},
        }
        config.write_text(json.dumps(settings), encoding="utf-8")
        config.chmod(0o600)
        args = [str(Path(candidate).resolve()), "--standalone", "--workspace", str(workspace),
                "--config", str(config), "--store", str(store)]
        plain = LineTerminal([*args, "--plain"], env)
        try:
            plain.expect(b"you> ")
            plain.send(b"mcp list unknown\r")
            plain.expect(b"approve> ")
            plain.send(b"y\r")
            plain.expect(b'"id":"mcp:unknown:echo"')
            plain.expect(b"you> ")
            plain.send(b'mcp call unknown echo {"text":"once"}\r')
            plain.expect(b"approve> ")
            plain.send(b"y\r")
            plain.expect(b"mcpOutcomeUnknown")
            plain.expect(b"you> ")
            finish(plain)
        finally:
            plain.close()
        calls = (workspace / "unknown.log").read_text(encoding="utf-8").splitlines()
        assert calls == ["launch", "call"], calls
        settings["agents"]["editor"]["permissionMode"] = "plan"
        settings["policy"] = {"block": [fixture.name]}
        config.write_text(json.dumps(settings), encoding="utf-8")
        session, = [row["sessionId"] for row in rows(store) if row["type"] == "expertHandoff"]
        frames = []
        terminal = Recorder([*args, "--session", session], env, 100, frames, time.monotonic())
        phases = {}
        phase = "startup"

        def observe(command, marker, name):
            nonlocal phase
            phase = name
            submit(terminal, command)
            sent = next(t for t, kind, data in reversed(frames) if kind == "i" and data == "\r")
            terminal.see(marker)
            phases[name] = round((time.monotonic() - terminal.origin - sent) * 1000, 2)

        try:
            verify_welcome(terminal, ["editor", "revoked", "Unavailable", "/resolve-expert", "/return"],
                           ["model      scripted/test", "API key required", "/connect", "mode       default"],
                           out / "recovery-welcome.txt")
            phase = "discover"
            submit(terminal, "/resolve-expert")
            found = wait_for(terminal, lambda: re.search(
                r"([a-zA-Z0-9_-]+) +mcp:unknown:echo +", terminal.screen.text()
            ))
            call = found[1]
            ready = next(t for t, kind, data in reversed(frames) if kind == "i" and data == "\r")
            phases["discover"] = round((time.monotonic() - terminal.origin - ready) * 1000, 2)
            observe(f"/resolve-expert {call} verified-fixture", "Verified outcome recorded.", "reconcile")
            observe("/return", "Owner: primary", "return")
            observe("read note.txt", "original", "read_after_return")
            audit = [row for row in rows(store) if row["type"] == "toolReconciled"]
            assert len(audit) == 1 and audit[0]["toolCallId"] == call
            assert (workspace / "unknown.log").read_text().splitlines() == calls
            (out / "recovery.json").write_text(json.dumps(
                {"call": call, "reconciliations": len(audit), "fixture_actions": calls},
            ) + "\n", encoding="utf-8")
            phase = "exit"
            finish(terminal)
            phase = "completed"
        finally:
            (out / "recovery-timing.json").write_text(
                json.dumps({"phase": phase, "observed_ms": phases}, indent=2) + "\n",
                encoding="utf-8",
            )
            (out / "recovery-last-frame.txt").write_text(terminal.screen.text(), encoding="utf-8")
            (out / "recovery-events.jsonl").write_text("".join(
                json.dumps({field: row[field] for field in (
                    "type", "at", "sequence", "sessionId", "runId", "toolCallId", "name", "status"
                ) if field in row}) + "\n" for row in rows(store)
            ), encoding="utf-8")
            terminal.close()
            header = {"version": 2, "width": 100, "height": 24, "title": "Revoked expert recovery"}
            (out / "recovery.cast").write_text(
                "\n".join(json.dumps(row, ensure_ascii=False) for row in [header, *frames]) + "\n",
                encoding="utf-8",
            )


def main(candidate, baseline, out, mode=None):
    out = Path(out).resolve()
    out.mkdir(parents=True, exist_ok=True)
    requests = []
    holds = {}
    started = time.monotonic()

    class Model(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def body(self):
            if self.headers.get("Transfer-Encoding") != "chunked":
                return self.rfile.read(int(self.headers["Content-Length"]))
            chunks = []
            while size := int(self.rfile.readline().split(b";")[0], 16):
                chunks.append(self.rfile.read(size))
                assert self.rfile.read(2) == b"\r\n"
            self.rfile.readline()
            return b"".join(chunks)

        def do_POST(self):
            assert self.path == "/v1/chat/completions"
            body = json.loads(self.body())
            message = [row["content"] for row in body["messages"] if row["role"] == "user"][-1]
            hold = None
            if message.startswith("hold "):
                hold = threading.Event()
                holds[len(requests)] = hold
            requests.append({"time_ms": round((time.monotonic() - started) * 1000, 2),
                             "model": body["model"], "message": message})
            # Only release the deliberately slow response after the driver
            # observes cancellation. Slow scheduling cannot make the normal
            # response win before the test gets a chance to send the key.
            if hold is not None:
                hold.wait()
            data = json.dumps({
                "choices": [{"message": {"role": "assistant", "content": f"Reply from {body['model']}"},
                             "finish_reason": "stop"}],
                "usage": {"prompt_tokens": 150, "completion_tokens": 5},
            }).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            try:
                self.wfile.write(data)
            except (BrokenPipeError, ConnectionResetError):
                pass

    env = {key: value for key, value in os.environ.items()
           if not key.startswith("HARNESS_") and not key.endswith("_API_KEY")}
    env["HARNESS_LANG"] = "en"
    with ThreadingHTTPServer(("127.0.0.1", 0), Model) as server:
        thread = threading.Thread(target=server.serve_forever)
        thread.start()
        try:
            with tempfile.TemporaryDirectory(prefix="handoff-", dir="/tmp") as temporary:
                root = Path(temporary)
                workspace = root / "work"
                workspace.mkdir()
                config = root / "config.json"
                config.write_text(json.dumps({
                    "schemaVersion": 2,
                    "defaultModel": "fixture/primary",
                    "aliases": {"primary-profile": {"model": "fixture/primary"}},
                    "connections": {"fixture": {
                        "protocol": "openai", "baseUrl": f"http://127.0.0.1:{server.server_port}/v1",
                        "noAuth": True, "discovery": "off", "stream": False,
                    }},
                    "agents": {
                        "editor": {"model": "fixture/editor", "instructions": "Edit text.",
                                   "permissionMode": "plan", "tools": ["history_search"]},
                        "auditor": {"model": "fixture/auditor", "instructions": "Check text."},
                    },
                    "expertRoutes": {"editor": ["edit", "either"], "auditor": ["either"]},
                }), encoding="utf-8")
                config.chmod(0o600)
                common = ["--standalone", "--config", str(config), "--workspace", str(workspace)]
                baseline_args = [str(Path(baseline).resolve()), *common]
                candidate_args = [str(Path(candidate).resolve()), *common]
                if mode in ("--matrix-only", "--diagnose-named", "--resident-only"):
                    default_config = root / "default.json"
                    settings = json.loads(config.read_text(encoding="utf-8"))
                    del settings["expertRoutes"]
                    default_config.write_text(json.dumps(settings), encoding="utf-8")
                    default_config.chmod(0o600)
                    default_args = [str(default_config) if arg == str(config) else arg
                                    for arg in candidate_args]
                    variants = [
                        ("baseline", baseline_args, ["primary"] * 3),
                        ("candidate_default", default_args, ["primary"] * 3),
                        ("candidate_handoff", candidate_args, ["editor"] * 3),
                        ("candidate_named", [*default_args, "--agent", "editor"], ["editor"] * 3),
                    ]
                    if mode == "--diagnose-named":
                        variants = [
                            ("candidate_named", [*default_args, "--agent", "editor"], ["editor"] * 3),
                            variants[2],
                        ]
                    results = []
                    sample = resident if mode == "--resident-only" else benchmark
                    rounds = len(variants)
                    for index in range(rounds):
                        for label, args, recipients in variants[index:] + variants[:index]:
                            results.append({
                                "round": index + 1, "variant": label,
                                **sample(args, env, root / f"{label}-{index}",
                                            recipients, requests, started),
                            })
                    (out / "matrix.json").write_text(
                        json.dumps(results, indent=2) + "\n", encoding="utf-8"
                    )
                    return
                assert mode is None, mode
                results = {
                    "baseline": benchmark(baseline_args, env, root / "baseline",
                                          ["primary", "primary", "primary"], requests, started),
                    "candidate": benchmark(candidate_args, env, root / "candidate",
                                           ["editor", "editor", "editor"], requests, started),
                }
                bad = json.loads(config.read_text(encoding="utf-8"))
                bad["agents"]["editor"]["model"] = "missing/editor"
                bad_config = root / "bad.json"
                bad_config.write_text(json.dumps(bad), encoding="utf-8")
                bad_config.chmod(0o600)
                bad_args = [str(bad_config) if arg == str(config) else arg for arg in candidate_args]
                before = len(requests)
                rejected = subprocess.run([*bad_args, "--store", str(root / "bad"), "exec",
                                           "edit: invalid model"],
                                          capture_output=True, text=True, env=env, timeout=20)
                assert rejected.returncode == 1, rejected
                assert not any(row["type"] == "expertHandoff" for row in rows(root / "bad"))
                assert len(requests) == before
                (out / "configuration-error.txt").write_text(rejected.stderr, encoding="utf-8")
                before = len(requests)
                error = subprocess.run([*candidate_args, "--store", str(root / "ambiguity"),
                                        "exec", "either: match"],
                                       capture_output=True, text=True, env=env, timeout=20)
                assert error.returncode == 1 and "Ambiguous expert request" in error.stderr, error
                assert len(requests) == before
                (out / "ambiguity.txt").write_text(error.stderr, encoding="utf-8")
                for columns in (100, 46):
                    begin = len(requests)
                    terminal_flow([*candidate_args, "--profile", "primary-profile"],
                                  env, root / f"pty-{columns}", columns, out, requests, holds, started)
                    results[f"pty_{columns}"] = {"requests": len(requests) - begin}
                    idle_revocation(candidate_args, env, config, root / f"revocation-{columns}",
                                    columns, out, requests, holds, started)
                auth_checks(candidate_args, config, env, root, out, requests)
                (out / "metrics.json").write_text(json.dumps(results, indent=2) + "\n", encoding="utf-8")
        finally:
            for hold in holds.values():
                hold.set()
            server.shutdown()
            thread.join()
            (out / "received.jsonl").write_text(
                "".join(json.dumps(row) + "\n" for row in requests), encoding="utf-8"
            )


if __name__ == "__main__":
    if len(sys.argv) == 5 and sys.argv[4] == "--recovery-only":
        recovery(*sys.argv[1:4])
    else:
        main(*sys.argv[1:])
