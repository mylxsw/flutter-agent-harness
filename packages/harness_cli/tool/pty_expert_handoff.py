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
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

sys.dont_write_bytecode = True
from pty_models import LineTerminal, ScreenTerminal, finish, settle, submit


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


def finish_with_summary(terminal, summary):
    terminal.send(b"/exit\r")
    terminal.expect(summary)
    terminal.expect(b"HARNESS_SMOKE_EXIT_0")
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


def terminal_flow(args, env, store, columns, out, requests):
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
            submit(second, prompt)
            wait_for(second, lambda: requests[-1]["message"] == prompt)
            second.send(key)
            started = next(
                r["runId"] for r in rows(store)
                if r["type"] == "runStarted" and r["message"] == prompt
            )
            wait_for(second, lambda: any(
                r.get("runId") == started and r.get("status") == "cancelled"
                for r in rows(store)
            ))
            second.see("Describe a task")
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
        second.close()
        header = {"version": 2, "width": columns, "height": 24, "title": "Expert handoff"}
        (out / f"handoff-{columns}.cast").write_text(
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
        try:
            verify_welcome(terminal, ["editor", "revoked", "Unavailable", "/resolve-expert", "/return"],
                           ["model      scripted/test", "API key required", "/connect", "mode       default"],
                           out / "recovery-welcome.txt")
            submit(terminal, "/resolve-expert")
            found = wait_for(terminal, lambda: re.search(
                r"([a-zA-Z0-9_-]+) +mcp:unknown:echo +", terminal.screen.text()
            ))
            call = found[1]
            submit(terminal, f"/resolve-expert {call} verified-fixture")
            terminal.see("Verified outcome recorded.")
            submit(terminal, "/return")
            terminal.see("Owner: primary")
            submit(terminal, "read note.txt")
            terminal.see("original")
            audit = [row for row in rows(store) if row["type"] == "toolReconciled"]
            assert len(audit) == 1 and audit[0]["toolCallId"] == call
            assert (workspace / "unknown.log").read_text().splitlines() == calls
            (out / "recovery.json").write_text(json.dumps(
                {"call": call, "reconciliations": len(audit), "fixture_actions": calls},
            ) + "\n", encoding="utf-8")
            finish(terminal)
        finally:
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
            requests.append({"time_ms": round((time.monotonic() - started) * 1000, 2),
                             "model": body["model"], "message": message})
            if message.startswith("hold "):
                time.sleep(2.5)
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
                        "editor": {"model": "fixture/editor", "instructions": "Edit text.", "permissionMode": "plan"},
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
                                  env, root / f"pty-{columns}", columns, out, requests)
                    results[f"pty_{columns}"] = {"requests": len(requests) - begin}
                auth_checks(candidate_args, config, env, root, out, requests)
                (out / "metrics.json").write_text(json.dumps(results, indent=2) + "\n", encoding="utf-8")
        finally:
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
