"""Benign stdio fixtures for the external CLI and ACP adapters."""
import json
from pathlib import Path
import subprocess
import sys


def emit(**row):
    print(json.dumps(row), flush=True)


def cli():
    prompt = sys.stdin.read()
    with open("starts", "a") as log:
        log.write("start\n")
    emit(type="session_started", sessionId="cli-fixture")
    subprocess.run(
        ["/bin/sh", "-c", "echo $$ > child.pid; while [ ! -f finish ]; do sleep .03; done"],
        check=True,
    )
    emit(type="turn_finished", status="completed", answer=prompt)


def acp():
    cancelled = False
    prompt_id = None
    approvals = 0

    def ask(title):
        emit(jsonrpc="2.0", id="approve-1",
             method="session/request_permission", params={
                 "sessionId": "fixture-acp",
                 "toolCall": {"toolCallId": title, "title": title},
                 "options": [{"optionId": "yes", "name": "Allow once", "kind": "allow_once"}],
             })

    for line in sys.stdin:
        row = json.loads(line)
        request_id = row.get("id")
        method = row.get("method")
        if method == "initialize":
            emit(jsonrpc="2.0", id=request_id, result={"protocolVersion": 1})
        elif method == "session/new":
            emit(jsonrpc="2.0", id=request_id, result={"sessionId": "fixture-acp"})
        elif method == "session/prompt":
            prompt_id = request_id
            emit(jsonrpc="2.0", method="session/update", params={
                "sessionId": "fixture-acp",
                "update": {"sessionUpdate": "agent_message_chunk",
                           "content": {"type": "text", "text": "ready"}},
            })
            ask("Read fixture")
        elif method == "session/cancel":
            cancelled = True
            Path("acp-cancel").write_text(row["params"]["sessionId"])
        elif method is None and request_id == "approve-1":
            approvals += 1
            Path("acp-choice" if approvals == 1 else "acp-second-choice").write_text(
                json.dumps(row["result"]["outcome"]))
            if not cancelled and approvals == 1:
                ask("Read a different fixture")
                continue
            emit(jsonrpc="2.0", id=prompt_id,
                 result={"stopReason": "cancelled" if cancelled else "end_turn"})
            return


if sys.argv[1] == "exec":
    cli()
elif sys.argv[1] == "acp":
    acp()
