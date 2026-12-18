"""Exercise compiled graph strategies on a real PTY and a loopback provider.

python3 packages/harness_cli/tool/pty_strategies.py CANDIDATE BASELINE OUTPUT [CRASH_LAUNCHER]
"""
import datetime
import json
import os
import signal
import subprocess
import sys
import tempfile
import termios
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

sys.dont_write_bytecode = True
from pty_expert_handoff import Recorder, rows, wait_for
from pty_models import settle

REPO = Path(__file__).resolve().parents[3]
MODES = ("supervisor", "team", "workflow", "swarm", "combined", "legacy", "legacy-candidate")
MEMBERS = ("lead", "alpha", "beta", "review")


def config_file(file, port, members=MEMBERS):
    config = {
        "schemaVersion": 2,
        "defaultModel": "fixture/primary",
        "connections": {"fixture": {
            "protocol": "openai", "baseUrl": f"http://127.0.0.1:{port}/v1",
            "noAuth": True, "discovery": "off", "stream": False,
        }},
        "subagentRoles": {name: {
            "model": "fixture/primary",
            "instructions": f"You are the fixture member {name}.",
            "tools": [],
        } for name in members},
    }
    staged = file.with_suffix(".new")
    staged.write_text(json.dumps(config), encoding="utf-8")
    staged.chmod(0o600)
    staged.replace(file)


def save_json(path, value):
    path.write_text(json.dumps(value, indent=2) + "\n", encoding="utf-8")


class Fixture(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def body(self):
        if self.headers.get("Transfer-Encoding") != "chunked":
            return self.rfile.read(int(self.headers["Content-Length"]))
        chunks = []
        while size := int(self.rfile.readline().split(b";")[0], 16):
            chunks.append(self.rfile.read(size))
            assert self.rfile.read(2) == b"\r\n"
        assert self.rfile.readline() == b"\r\n"
        return b"".join(chunks)

    def do_POST(self):
        started = time.monotonic()
        message = json.loads(self.body())
        data = message["messages"][-1]["content"]
        if isinstance(data, list):
            data = "".join(part.get("text", "") for part in data)
        data = json.loads(data[data.index("{"):])
        phase = data.get("phase", "workflow")
        entry = {
            "time_ms": round((started - self.server.origin) * 1000, 2),
            "task": data["task"], "phase": phase, "version": data.get("version"),
            "model": message["model"], "tool_count": len(message.get("tools", [])),
            "approved_first_revision": data.get("inputs", {}).get("left")
                if data["task"] == "join" else None,
        }
        self.server.requests.append(entry)
        if self.server.hold_phase == phase:
            self.server.hold.wait(12)
        else:
            time.sleep(0.025)

        outputs = {key: f"{data['task']} v{data.get('version', 1)}"
                   for key in data.get("requiredOutputs", [])}
        reply = {
            "workflow": lambda: outputs,
            "assign": lambda: {"action": "assign", "member": "alpha",
                               "instructions": "Review this proposal."},
            "discover": lambda: {"action": "claim"},
            "work": lambda: {"action": "submit", "outputs": outputs},
            "review": lambda: {"action": "return", "feedback": "Please revise."}
            if data["version"] == 1 and data["strategy"] == "team"
            else {"action": "finalize", "version": data["version"],
                  "outputs": {port: "supervisor final" for port in data["proposal"]}}
            if data["strategy"] == "supervisor" else {"action": "approve"},
            "coordinate": lambda: {"action": "handoff", "peer": data["eligiblePeers"][0],
                                   "message": "Continue the proposal review."}
            if data["eligiblePeers"] else {"action": "finish", "outputs": outputs},
        }[phase]()
        if self.server.invalid and phase == "coordinate":
            reply = {"action": "handoff", "peer": "outside", "message": "Out of scope."}
        body = json.dumps({
            "id": "fixture", "object": "chat.completion", "created": 1,
            "model": message["model"], "choices": [{
                "index": 0, "finish_reason": "stop",
                "message": {"role": "assistant", "content": json.dumps(reply)},
            }], "usage": {"prompt_tokens": 20, "completion_tokens": 10, "total_tokens": 30},
        }).encode()
        entry["reply_ms"] = round((time.monotonic() - started) * 1000, 2)
        try:
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            entry["client_closed"] = True


def measure(args, env, store, fixture, expected=0):
    requests = fixture.requests
    count = len(requests)
    start = time.monotonic()
    proc = subprocess.run(args, text=True, capture_output=True, env=env, timeout=20)
    elapsed = (time.monotonic() - start) * 1000
    assert proc.returncode == expected, (args, proc.stdout, proc.stderr)
    result = json.loads(proc.stdout)
    hits = requests[count:]
    process_start = (start - fixture.origin) * 1000
    first_request = hits[0]["time_ms"] if hits else None
    last_reply = max((hit["time_ms"] + hit.get("reply_ms", 0) for hit in hits),
                     default=None)
    journal = list(rows(store))
    header = next(row for row in journal if row["type"] == "graphCreated")
    actions = [row for row in journal if row["type"].startswith("graphEffect")]
    dispatched = [row["key"] for row in actions if row["type"] == "graphEffectDispatch"]
    records = list((store / "graph-effects").glob("*.json"))
    return result, {
        "run": result["run"],
        "plan_digest": result["planDigest"],
        "executable": Path(args[0]).name,
        "worker_binding": header.get("workerBinding"),
        "strategy_authority_digest": header.get("strategyAuthorityDigest"),
        "elapsed_ms": round(elapsed, 2),
        "startup_to_provider_ms": None if first_request is None else round(first_request - process_start, 2),
        "provider_span_ms": None if first_request is None else round(last_reply - first_request, 2),
        "last_reply_to_exit_ms": None if last_reply is None else round(process_start + elapsed - last_reply, 2),
        "provider_requests": len(hits),
        "effect_dispatches": len(dispatched),
        "actual_effects": len(records),
        "duplicate_dispatches": len(dispatched) - len(set(dispatched)),
        "duplicate_effects": len(records) - len({
            json.loads(record.read_text())["key"] for record in records
        }),
    }


def wait_frame(terminal, marker, frames):
    terminal.see(marker)
    settle(terminal, 0.25)
    frame = terminal.screen.text()
    settle(terminal, 0.15)
    assert terminal.screen.text() == frame, (marker, frame, terminal.screen.text())
    assert all(len(line) <= terminal.screen.cols for line in frame.splitlines())
    assert frame.count("Budget") <= 1
    frames[marker] = frame
    return frame


def terminal_run(command, store, fixture, env, width, out, key):
    fixture.hold_phase = "review"
    fixture.hold.clear()
    events, frames = [], {}
    term = Recorder(command + ["--interactive"], env, width, events, time.monotonic())
    before = len(fixture.requests)
    try:
        wait_frame(term, "Ready", frames)
        term.send(b"\r")
        wait_for(term, lambda: any(
            hit["phase"] == "review" for hit in fixture.requests[before:]))
        term.send(key)
        wait_for(term, lambda: any(
            row["type"] == "strategyStopped" and row["reason"] == "cancelled"
            for row in rows(store)))
        stopped = wait_frame(term, "Enter resume", frames)
        assert "cancelled" in stopped and "Running" not in stopped, stopped
        fixture.hold_phase = None
        fixture.hold.set()
        term.send(b"\r")
        complete = wait_frame(term, "completed", frames)
        assert "Running" not in complete and "Stopping" not in complete, complete
        term.send(b"\x1b" if width == 100 else b"\r")
        term.expect(b"HARNESS_SMOKE_EXIT_0")
        after = termios.tcgetattr(term.slave)
        assert (term.before[3] ^ after[3]) & (termios.ECHO | termios.ICANON) == 0
        os.write(term.release_fd, b"verified\n")
        assert term.process.wait(timeout=10) == 0
        assert sum(hit["phase"] == "discover" for hit in fixture.requests[before:]) == 1
        effects = list((store / "graph-effects").glob("*.json"))
        assert len(effects) == 1
    finally:
        fixture.hold.set()
        term.close()
        header = {"version": 2, "width": width, "height": 24, "env": {"TERM": "xterm-256color"}}
        (out / f"terminal-{width}.cast").write_text("".join(
            json.dumps(row) + "\n" for row in [header, *events]), encoding="utf-8")
        save_json(out / f"frames-{width}.json", frames)


def main(candidate, baseline, output, crash_launcher=None):
    candidate, baseline, output = [Path(arg).resolve() for arg in (candidate, baseline, output)]
    output.mkdir(parents=True, exist_ok=True)
    env = {k: v for k, v in os.environ.items() if
           not k.endswith("_API_KEY") and k not in {"HARNESS_CONFIG", "OPENAI_BASE_URL"}}
    env["HARNESS_LANG"] = "en"
    with ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as fixture:
        fixture.origin = time.monotonic()
        fixture.hold = threading.Event()
        fixture.hold_phase = None
        fixture.invalid = False
        fixture.requests = []
        service = threading.Thread(target=fixture.serve_forever)
        service.start()
        try:
            with tempfile.TemporaryDirectory(prefix="harness-strategies-", dir="/tmp") as tmp:
                root = Path(tmp)
                config = root / "config.json"
                config_file(config, fixture.server_port)
                (root / "proposal.txt").write_bytes(
                    (REPO / "example/strategies/proposal.txt").read_bytes())

                def manifest(mode, case, **fields):
                    plan = json.loads((REPO / f"example/strategies/{mode}.json").read_text())
                    plan.update(fields)
                    file = root / f"{case}.json"
                    save_json(file, plan)
                    return file

                def cmd(case, plan, exe=candidate):
                    mode = json.loads(plan.read_text()).get("strategy")
                    return [str(exe), "graph", "run", "--id", case,
                            "--store", str(root / f"store-{case}"), "--manifest", str(plan),
                            "--config", str(config), "--model", "fixture/primary",
                            *(["--strategy", mode] if mode else [])]

                def resume(run):
                    manifest_index = run.index("--manifest")
                    return [*run[:2], "resume", *run[3:manifest_index],
                            *run[manifest_index + 2:]]

                def store(case):
                    return root / f"store-{case}"

                metrics = []
                for repeat in range(3):
                    for mode in MODES:
                        case = f"{mode}-{repeat}"
                        plan = manifest("legacy" if mode == "legacy-candidate" else mode, case)
                        command = cmd(case, plan, baseline if mode == "legacy" else candidate)
                        start = len(fixture.requests)
                        result, sample = measure(command, env, store(case), fixture)
                        if mode in ("team", "combined"):
                            assert [row["approved_first_revision"]
                                    for row in fixture.requests[start:] if row["task"] == "join"] == ["first v2"]
                        if mode == "supervisor":
                            assert [row["approved_first_revision"]
                                    for row in fixture.requests[start:] if row["task"] == "join"] == ["supervisor final"]
                        assert result["state"] == "completed", result
                        assert sample["actual_effects"] == 1 and sample["duplicate_effects"] == 0
                        assert sample["duplicate_dispatches"] == 0
                        assert sample["provider_requests"] == {
                            "supervisor": 6, "team": 8, "workflow": 4, "swarm": 5,
                            "combined": 8, "legacy": 4, "legacy-candidate": 4,
                        }[mode]
                        sample.update(mode=mode, replicate=repeat + 1, success=True)
                        metrics.append(sample)
                        print(case, sample, flush=True)

                for label, binary, mode in (
                    ("candidate", candidate, "legacy"),
                    ("candidate-v2", candidate, "combined"),
                    ("baseline", baseline, "legacy"),
                ):
                    case = f"forbidden-edge-{label}"
                    rejected = manifest(mode, case, aggregate=["first.review"])
                    proc = subprocess.run(cmd(case, rejected, binary), text=True,
                                          capture_output=True, env=env, timeout=20)
                    assert proc.returncode != 0 and "Unauthorized artifact edge" in proc.stderr
                    assert not store(case).exists()
                    (output / f"{case}.txt").write_text(proc.stderr, encoding="utf-8")

                for width, key in ((100, b"\x1b"), (46, b"\x03")):
                    case = f"terminal-{width}"
                    terminal_run(cmd(case, manifest("combined", case)), store(case),
                                 fixture, env, width, output, key)
                    result, run = measure(resume(cmd(case, root / f"{case}.json")),
                                          env, store(case), fixture)
                    assert result["state"] == "completed" and run["provider_requests"] == 0
                    save_json(output / f"persisted-{width}.json", result)

                case = "receipt-recovery"
                command = cmd(case, manifest("combined", case))
                paused, first = measure(command + ["--pause-after-receipt", "publish"],
                                        env, store(case), fixture, expected=1)
                assert paused["tasks"]["publish"]["receiptSource"] == "adapter"
                assert first["actual_effects"] == 1
                done, second = measure(resume(command), env, store(case), fixture)
                assert done["state"] == "completed" and second["provider_requests"] == 1
                assert second["actual_effects"] == 1 and second["duplicate_dispatches"] == 0
                save_json(output / "receipt-recovery.json", {"paused": first, "resumed": second})

                case = "invalid-decision"
                fixture.invalid = True
                result, _ = measure(cmd(case, manifest("swarm", case)), env,
                                    store(case), fixture, expected=1)
                fixture.invalid = False
                assert result["tasks"]["first"]["status"] == "invalidDecision"

                case = "budget"
                command = cmd(case, manifest("team", case, budget=9))
                fixture.hold_phase = "review"
                fixture.hold.clear()
                count = len(fixture.requests)
                proc = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
                try:
                    until(lambda: any(hit["phase"] == "review" for hit in fixture.requests[count:]))
                    proc.send_signal(signal.SIGINT)
                    stdout, stderr = proc.communicate(timeout=10)
                    assert proc.returncode == 1, (stdout, stderr)
                    assert json.loads(stdout)["tasks"]["first"]["status"] == "cancelled"
                finally:
                    if proc.poll() is None:
                        proc.kill()
                        proc.communicate()
                    fixture.hold_phase = None
                    fixture.hold.set()
                result, retry = measure(resume(command), env, store(case), fixture, expected=1)
                assert result["tasks"]["first"]["status"] == "budget" and retry["provider_requests"] == 0

                for case in ("revoked", "restart"):
                    command = cmd(case, manifest("combined", case))
                    fixture.hold_phase = "review"
                    fixture.hold.clear()
                    count = len(fixture.requests)
                    proc = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
                    try:
                        until(lambda: any(hit["phase"] == "review" for hit in fixture.requests[count:]))
                        if case == "revoked":
                            # The in-flight reviewer is the actor being revoked.
                            config_file(config, fixture.server_port, ("lead", "alpha", "beta"))
                            stdout, stderr = proc.communicate(timeout=10)
                            assert proc.returncode == 1, (stdout, stderr)
                            result = json.loads(stdout)
                            assert result["tasks"]["first"]["status"] == "revoked", result
                            save_json(output / "revoked.json", result)
                        else:
                            proc.kill()
                            proc.communicate(timeout=10)
                    finally:
                        if proc.poll() is None:
                            proc.kill()
                            proc.communicate()
                        fixture.hold_phase = None
                        fixture.hold.set()
                        config_file(config, fixture.server_port)
                    if case == "restart":
                        before = len(fixture.requests)
                        result, recovery = measure(resume(command), env, store(case), fixture)
                        assert result["state"] == "completed", result
                        assert all(row["phase"] != "discover" for row in fixture.requests[before:])
                        assert recovery["actual_effects"] == 1 and recovery["duplicate_effects"] == 0
                        save_json(output / "restart.json", {"result": result, "metrics": recovery})

                case = "strategy-in-flight-deadline"
                command = cmd(case, manifest("supervisor", case, parallel=1, deadlineMs=4000))
                fixture.hold_phase = "assign"
                fixture.hold.clear()
                try:
                    result, sample = measure(command, env, store(case), fixture, expected=1)
                    assert result["stopReason"] == "deadline"
                    assert result["tasks"]["first"]["decisions"] == [] and "aggregate" not in result
                    assert sample["provider_requests"] == 1 and sample["actual_effects"] == 0
                    save_json(output / f"{case}.json", {"result": result, "metrics": sample})
                finally:
                    fixture.hold_phase = None
                    fixture.hold.set()

                if crash_launcher:
                    launcher = str(Path(crash_launcher).resolve())
                    for reason in ("cancelled", "deadline"):
                        case = f"before-worker-{reason}"
                        plan = manifest("workflow", case, parallel=1, deadlineMs=4000)
                        command = cmd(case, plan)
                        count = len(fixture.requests)
                        pending = subprocess.Popen(
                            [launcher, "holdBeforeWorker", *command[1:]],
                            env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                        try:
                            until(lambda: (store(case) / "worker-ready").exists())
                            if reason == "cancelled":
                                pending.send_signal(signal.SIGINT)
                                time.sleep(0.2)
                            else:
                                header = next(row for row in rows(store(case))
                                              if row["type"] == "graphCreated")
                                deadline = datetime.datetime.fromisoformat(header["deadline"]).timestamp()
                                time.sleep(max(0, deadline - time.time()) + 0.05)
                            (store(case) / "worker-release").touch()
                            output_bytes, errors = pending.communicate(timeout=15)
                        finally:
                            if pending.poll() is None:
                                pending.kill()
                                pending.communicate()
                        assert pending.returncode == 1, errors.decode()
                        result = json.loads(output_bytes)
                        assert result["stopReason"] == reason and "aggregate" not in result
                        assert result["tasks"]["first"]["status"] == reason
                        assert not any(row["type"] in ("commit", "publish")
                                       for row in rows(store(case)))
                        assert len(fixture.requests) == count
                        save_json(output / f"{case}.json", {"result": result, "requests": 0})

                    case = "final-receipt-restart"
                    plan = manifest("supervisor", case, parallel=1, budget=8)
                    command = cmd(case, plan)
                    count = len(fixture.requests)
                    interrupted = subprocess.run(
                        [launcher, "afterCancelledFinalReceipt", *command[1:]],
                        env=env, capture_output=True, timeout=30)
                    assert interrupted.returncode == -signal.SIGKILL, interrupted.stderr.decode()
                    assert len(fixture.requests) - count == 3
                    prefix = list(rows(store(case)))
                    assert sum(row["type"] == "strategyReceipt" for row in prefix) == 3
                    stopped = [row for row in prefix if row["type"] == "strategyStopped"]
                    assert len(stopped) == 1 and stopped[0]["reason"] == "cancelled"
                    responses = [row for row in prefix if row["type"] == "modelResponded"]
                    assert len(responses) == 1 and responses[0]["kind"] == "incomplete"
                    assert not any(row["type"] == "runFinished" for row in prefix)
                    result, recovery = measure(resume(command), env, store(case), fixture)
                    assert result["state"] == "completed" and result["tasks"]["first"]["attempt"] == 1
                    assert result["budget"] == {"limit": 8, "charged": 8, "reserved": 0}
                    assert recovery["provider_requests"] == 3 and recovery["actual_effects"] == 1
                    assert recovery["duplicate_dispatches"] == 0
                    assert [row["approved_first_revision"] for row in fixture.requests[count:]
                            if row["task"] == "join"] == ["supervisor final"]
                    status_command = [*resume(command)[:2], "status", *resume(command)[3:]]
                    reopened, check = measure(status_command, env, store(case), fixture)
                    assert reopened == result and check["provider_requests"] == 0
                    final_rows = list(rows(store(case)))
                    first_run = [row for row in final_rows
                                 if row.get("sessionId") == result["tasks"]["first"]["session"]]
                    assert sum(row["type"] == "modelResponded" for row in first_run) == 1
                    assert sum(row["type"] == "runFinished" for row in first_run) == 1
                    save_json(output / "final-receipt-restart.json",
                              {"result": result, "initial_requests": 3, "resume_metrics": recovery,
                               "reopen_metrics": check})

                    case = "removed-reviewer-effect"
                    plan = manifest("combined", case)
                    data = json.loads(plan.read_text())
                    next(task for task in data["tasks"] if task["id"] == "publish")["role"] = "external-consumer"
                    save_json(plan, data)
                    command = cmd(case, plan)
                    stopped = subprocess.run(
                        [str(Path(crash_launcher).resolve()), "afterStandaloneEffect", *command[1:]],
                        env=env, capture_output=True, timeout=30)
                    assert stopped.returncode == -signal.SIGKILL, stopped.stderr.decode()
                    effects = store(case) / "graph-effects"
                    records = list(effects.glob("*.json"))
                    assert len(records) == 1
                    receipt = json.loads(records[0].read_text())["receipt"]

                    config_file(config, fixture.server_port, ("lead", "alpha", "beta"))
                    recover = resume(command)
                    inspect = [*recover[:2], "status", *recover[3:]]
                    pending, status_sample = measure(inspect, env, store(case), fixture)
                    task = pending["tasks"]["publish"]
                    assert task["status"] == "effectUnresolved" and task["pendingDispatch"] == 1
                    assert status_sample["provider_requests"] == 0
                    resolve = [*recover[:2], "resolve", *recover[3:], "--task", "publish",
                               "--key", task["key"], "--dispatch", "1", "--receipt", receipt]
                    cleared, resolve_sample = measure(resolve, env, store(case), fixture)
                    assert cleared["tasks"]["publish"]["receiptSource"] == "operator"
                    assert resolve_sample["provider_requests"] == 0
                    done, recovery = measure(recover, env, store(case), fixture)
                    assert done["state"] == "completed" and recovery["provider_requests"] == 1
                    assert recovery["actual_effects"] == 1 and recovery["duplicate_dispatches"] == 0
                    assert len((effects / "invocations").read_text().splitlines()) == 1
                    save_json(output / "removed-reviewer-effect.json", {
                        "status": pending, "resolution": cleared, "resumed": done,
                        "status_metrics": status_sample, "resolve_metrics": resolve_sample,
                        "resume_metrics": recovery, "adapter_invocations": 1,
                    })

                for case in ("terminal-100", "terminal-46", "restart", "revoked", "budget"):
                    save_json(output / f"journal-{case}.json", [
                        {key: row[key] for key in (
                            "type", "at", "sequence", "sessionId", "runId", "status",
                            "task", "index", "phase", "actor", "reason", "dispatch"
                        ) if key in row}
                        for row in rows(store(case))])
                assert all(row["tool_count"] == 0 for row in fixture.requests)
                save_json(output / "metrics.json", metrics)
        finally:
            fixture.shutdown()
            service.join()
            save_json(output / "requests.json", fixture.requests)


def until(predicate):
    deadline = time.monotonic() + 12
    while not predicate():
        if time.monotonic() > deadline:
            raise AssertionError("Timed out waiting for the fixture request")
        time.sleep(0.02)


if __name__ == "__main__":
    main(*sys.argv[1:])
