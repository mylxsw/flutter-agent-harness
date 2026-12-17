"""Run the compiled handoff flow against a loopback model fixture.

    python3 packages/harness_cli/tool/pty_expert_handoff.py CANDIDATE BASELINE OUT
"""

import codecs
import json
import os
import select
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

sys.dont_write_bytecode = True
from pty_models import ScreenTerminal, finish, settle, submit


class Recorder(ScreenTerminal):
    def __init__(self, args, env, columns, frames, origin):
        super().__init__(args, env, columns=columns)
        self.frames = frames
        self.origin = origin
        self.decoder = codecs.getincrementaldecoder("utf-8")()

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


def terminal_flow(args, env, store, columns, out, requests):
    frames = []
    origin = time.monotonic()
    args = [*args, "--store", str(store)]
    first = Recorder(args, env, columns, frames, origin)
    try:
        try:
            first.see("Describe a task or ask a question…")
        except AssertionError as error:
            raise AssertionError(
                f"Initial {columns}-column frame: {first.output[-2048:]!r}"
            ) from error
        submit(first, "edit: sentence")
        first.see("Reply from editor")
        first.see("Owner: editor")
        session = next(r["sessionId"] for r in rows(store) if r["type"] == "expertHandoff")
        submit(first, "first followup")
        wait_for(first, lambda: sum(r.get("status") == "completed" for r in rows(store)) == 2)
        assert [r["model"] for r in requests[-2:]] == ["editor", "editor"]
        finish(first)
    finally:
        first.close()
    second = Recorder([*args, "--session", session], env, columns, frames, origin)
    try:
        second.see("editor")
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
        assert "Describe a task or ask a question…" in second.screen.text()
        assert [r["model"] for r in requests[-4:]] == ["editor", "editor", "editor", "primary"]
        assert sum(r["type"] == "expertReturned" for r in rows(store)) == 1
        assert sum(r.get("message") == "primary followup" for r in rows(store)) == 1
        (out / f"screen-{columns}.txt").write_text(second.screen.text(), encoding="utf-8")
        finish(second)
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
                    "connections": {"fixture": {
                        "protocol": "openai", "baseUrl": f"http://127.0.0.1:{server.server_port}/v1",
                        "noAuth": True, "discovery": "off", "stream": False,
                    }},
                    "agents": {
                        "editor": {"model": "fixture/editor", "instructions": "Edit text."},
                        "auditor": {"model": "fixture/auditor", "instructions": "Check text."},
                    },
                    "expertRoutes": {"editor": ["edit", "either"], "auditor": ["either"]},
                }), encoding="utf-8")
                config.chmod(0o600)
                common = ["--standalone", "--config", str(config), "--workspace", str(workspace)]
                baseline_args = [str(Path(baseline).resolve()), *common]
                candidate_args = [str(Path(candidate).resolve()), *common]
                if mode in ("--matrix-only", "--diagnose-named"):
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
                    ]
                    if mode == "--diagnose-named":
                        variants = [
                            ("candidate_named", [*default_args, "--agent", "editor"], ["editor"] * 3),
                            variants[-1],
                        ]
                    results = []
                    for index in range(len(variants)):
                        for label, args, recipients in variants[index:] + variants[:index]:
                            results.append({
                                "round": index + 1, "variant": label,
                                **benchmark(args, env, root / f"{label}-{index}",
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
                before = len(requests)
                error = subprocess.run([*candidate_args, "--store", str(root / "ambiguity"),
                                        "exec", "either: match"],
                                       capture_output=True, text=True, env=env, timeout=20)
                assert error.returncode == 1 and "Ambiguous expert request" in error.stderr, error
                assert len(requests) == before
                for columns in (100, 46):
                    begin = len(requests)
                    terminal_flow(candidate_args, env, root / f"pty-{columns}", columns, out, requests)
                    results[f"pty_{columns}"] = {"requests": len(requests) - begin}
                (out / "metrics.json").write_text(json.dumps(results, indent=2) + "\n", encoding="utf-8")
        finally:
            server.shutdown()
            thread.join()
            (out / "received.jsonl").write_text(
                "".join(json.dumps(row) + "\n" for row in requests), encoding="utf-8"
            )


if __name__ == "__main__":
    main(*sys.argv[1:])
