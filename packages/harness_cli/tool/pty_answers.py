"""Verify assistant answers in the compiled plain CLI and full-screen TUI.

    python3 packages/harness_cli/tool/pty_answers.py path/to/harness
"""
import json
import sys
import tempfile
import time
from pathlib import Path

sys.dont_write_bytecode = True
from pty_models import (  # noqa: E402
    Fixture, LineTerminal, ScreenTerminal, environment, finish, see_row,
    settle, submit,
)


def answer_counts(terminal, answer):
    rows = [row.strip() for row in terminal.screen.text().splitlines()]
    matches = [row for row in rows if answer in row]
    assistant = matches.count(f"● {answer}")
    return assistant, len(matches) - assistant


def assert_answers(terminal, answer, expected):
    # The journal can finish before the emulator receives the final frame.
    deadline = time.monotonic() + 20
    while answer_counts(terminal, answer)[0] < expected:
        assert time.monotonic() < deadline, terminal.screen.text()
        terminal.drain(0.1)
    terminal.see("Describe a task")
    settle(terminal, 0.2)
    assistant, notices = answer_counts(terminal, answer)
    print(f"TUI {answer!r}: {assistant} assistant, {notices} notices", flush=True)
    assert (assistant, notices) == (expected, 0), terminal.screen.text()


def plain_turns(args, env, messages, answer, tool=False, usage=None):
    terminal = LineTerminal([*args, "--plain"], env)
    try:
        terminal.expect(b"you> ")
        for count, message in enumerate(messages, 1):
            terminal.send(message.encode() + b"\r")
            terminal.expect(b"you> ")
            output = terminal.everything.decode()
            actual = output.count(answer)
            print(f"Plain {answer!r}: {actual} outputs", flush=True)
            assert actual == count, output
        if tool:
            assert "> read_file fixture.txt" in output, output
            assert "< ok: 1 lines" in output, output
        if usage is not None:
            assert f"{usage} tokens (turn) · 0 cached · 5 reasoning" in output, output
            terminal.send(b"/usage\r")
            terminal.expect(b"you> ")
            output = terminal.everything.decode()
            assert f"Reported totals  {usage} tokens" in output, output
        finish(terminal)
        assert terminal.everything.decode().count(answer) == len(messages)
    finally:
        terminal.close()


def tui_turns(args, env, store, messages, answer, streaming=False, tool=False):
    terminal = ScreenTerminal(args, env)
    try:
        for count, message in enumerate(messages, 1):
            terminal.see("Describe a task")
            submit(terminal, message)
            started = terminal.await_event(
                store, "runStarted", lambda row: row["message"] == message
            )
            finished = terminal.await_event(
                store, "runFinished", lambda row: row["runId"] == started["runId"]
            )
            assert finished["status"] == "completed", finished
            terminal.see("Describe a task")
            if tool:
                see_row(terminal, "✓", "read_file", "fixture.txt", "1 lines")
            assert_answers(terminal, answer, count)
            terminal.see("usage:")
            see_row(terminal, "300 in / 24 out" if tool else "120 in / 12 out")
            assert terminal.screen.text().count("usage:") == count, terminal.screen.text()
        finish(terminal)
    finally:
        terminal.close()

    journal, = store.glob("*/events.jsonl")
    rows = [json.loads(line) for line in journal.read_text().splitlines()]
    deltas = [row["text"] for row in rows if row["type"] == "modelOutputDelta"]
    assert "".join(deltas) == (answer if streaming else ""), deltas
    recorded = [
        row["text"] for row in rows
        if row["type"] == "modelResponded" and row["kind"] == "answer"
    ]
    assert recorded == [answer] * len(messages), recorded


def resume_tui(args, env, answer, count):
    terminal = ScreenTerminal([*args, "--continue"], env)
    try:
        terminal.see("Describe a task")
        terminal.see(answer)
        assert_answers(terminal, answer, count)
        assert terminal.screen.text().count("usage:") == count
        finish(terminal)
    finally:
        terminal.close()


def tui_usage(args, env, store, fixture):
    terminal = ScreenTerminal(args, env)
    try:
        terminal.see("Describe a task")
        submit(terminal, "/usage")
        terminal.see("No session yet.")
        terminal.send(b"/us")
        terminal.see("Token usage for this session")
        terminal.send(b"\x1b")
        for message, model, connection in [
            ("first", "fixture-first", "buffered"),
            ("second", "fixture-second", "thinking"),
        ]:
            submit(terminal, f"/model {connection}/{model}")
            terminal.see(f"{connection}/{model}")
            submit(terminal, message)
            started = terminal.await_event(store, "runStarted", lambda row: row["message"] == message)
            terminal.await_event(store, "runFinished", lambda row: row["runId"] == started["runId"])
            see_row(terminal, "usage:", f"{connection}/{model}")
        see_row(terminal, "200 in / 15 out")
        submit(terminal, "/usage")
        see_row(terminal, "Current model", "thinking/fixture-second")
        see_row(terminal, "Current context", "estimated")
        see_row(terminal, "Reported totals", "320 in / 27 out")
        settle(terminal, 0.3)
        print("TUI /usage after switching models:\n" + terminal.screen.text().rstrip(), flush=True)
        finish(terminal)
    finally:
        terminal.close()

    requests = fixture.requests()
    terminal = ScreenTerminal([*args, "--continue"], env)
    try:
        terminal.see("Describe a task")
        see_row(terminal, "usage:", "buffered/fixture-first")
        see_row(terminal, "usage:", "thinking/fixture-second")
        submit(terminal, "/usage")
        see_row(terminal, "Current model", "buffered/fixture-model")
        see_row(terminal, "Reported totals", "320 in / 27 out")
        assert fixture.requests() == requests
        finish(terminal)
    finally:
        terminal.close()


def main(executable):
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        work = root / "work"
        work.mkdir()
        (work / "fixture.txt").write_text("synthetic fixture", encoding="utf-8")
        config = root / "config.json"
        fixture = Fixture(root / "requests.jsonl")
        try:
            config.write_text(json.dumps({
                "schemaVersion": 2,
                "connections": {
                    "thinking": {
                        "protocol": "gemini",
                        "baseUrl": fixture.url("/terminal-gemini"),
                        "noAuth": True,
                        "discovery": "off",
                        "stream": True,
                    },
                    **{
                        name: {
                            "protocol": "openai",
                            "baseUrl": fixture.url("/terminal/v1"),
                            "noAuth": True,
                            "discovery": "off",
                            "stream": streaming,
                        }
                        for name, streaming in [("buffered", False), ("streamed", True)]
                    },
                },
            }), encoding="utf-8")
            env = environment(fixture)
            for case, model, messages, answer in [
                ("buffered", "buffered", ["hi", "again"], "Fixture reply"),
                ("streamed", "streamed", ["hi"], "Fixture reply"),
                ("tool", "buffered", ["read fixture"], "Fixture read complete"),
            ]:
                print(f"PTY answers: {case}", flush=True)
                args = [executable, "--workspace", str(work), "--config", str(config),
                        "--model", f"{model}/fixture-model", "--tier", "semi_auto"]
                plain_turns([*args, "--store", str(root / f"plain-{case}")],
                            env, messages, answer, tool=case == "tool")
                store = root / f"tui-{case}"
                tui_args = [*args, "--store", str(store)]
                tui_turns(tui_args, env, store, messages, answer,
                          streaming=case == "streamed", tool=case == "tool")
                if case == "buffered":
                    print("PTY answers: replay buffered turns", flush=True)
                    requests = fixture.chats()
                    resume_tui(tui_args, env, answer, len(messages))
                    assert fixture.chats() == requests
            store = root / "tui-usage"
            plain_turns([executable, "--workspace", str(work), "--config", str(config),
                         "--store", str(root / "plain-gemini"), "--model", "thinking/fixture-second"],
                        env, ["hi"], "Gemini fixture reply", usage="200 in / 15 out")
            tui_usage([executable, "--workspace", str(work), "--config", str(config),
                       "--store", str(store), "--model", "buffered/fixture-model"],
                      env, store, fixture)
        finally:
            fixture.stop()


if __name__ == "__main__":
    main(str(Path(sys.argv[1]).resolve()))
