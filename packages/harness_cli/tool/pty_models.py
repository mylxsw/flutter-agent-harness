"""Model configuration acceptance in a real terminal, in the order the
design describes: first setup against a gateway, daily switching in the
full-screen UI, a gateway without a model list, a custom ID, offline use of
the cached list, and a schema 1 configuration that keeps working.

Every model call goes to tool/model_fixture.dart, a deterministic HTTP
fixture, whose request log shows which connection, key and model each chat
really used.

    python3 packages/harness_cli/tool/pty_models.py path/to/harness
"""
import codecs
import json
import os
import re
import select
import subprocess
import unicodedata
import sys
import tempfile
import time
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "tool"))
from pty_smoke import Terminal  # noqa: E402

class Screen:
    """Just enough of a VT100 to read what the full-screen UI shows: cursor
    moves, erases and text. Colors and modes are ignored."""

    def __init__(self, rows=24, cols=110):
        self.rows, self.cols = rows, cols
        self.grid = [[" "] * cols for _ in range(rows)]
        self.r = self.c = 0
        self.decoder = codecs.getincrementaldecoder("utf-8")("replace")
        self.pending = ""

    def put(self, ch):
        if self.c >= self.cols:
            self.c = 0
            self.newline()
        self.grid[self.r][self.c] = ch
        self.c += 2 if unicodedata.east_asian_width(ch) in "WF" else 1

    def newline(self):
        if self.r == self.rows - 1:
            self.grid.pop(0)
            self.grid.append([" "] * self.cols)
        else:
            self.r += 1

    def feed(self, data):
        text = self.pending + self.decoder.decode(data)
        self.pending = ""
        i = 0
        while i < len(text):
            ch = text[i]
            if ch == "\x1b":
                m = re.compile(r"\x1b\[([0-?]*)([ -/]*)([@-~])").match(text, i)
                if m:
                    self.csi(m.group(1), m.group(3))
                    i = m.end()
                    continue
                m = re.compile(r"\x1b\][^\x07\x1b]*(\x07|\x1b\\)").match(text, i)
                if m:
                    i = m.end()
                    continue
                incomplete = i + 1 >= len(text) or (
                    text[i + 1] == "[" and not re.compile(r"\x1b\[[0-?]*[ -/]*[@-~]").match(text, i)
                ) or (text[i + 1] == "]" and "\x07" not in text[i:] and "\x1b\\" not in text[i:])
                if incomplete:
                    self.pending = text[i:]
                    return
                i += 2
                continue
            if ch == "\r":
                self.c = 0
            elif ch == "\n":
                self.newline()
            elif ch == "\b":
                self.c = max(0, self.c - 1)
            elif ch >= " ":
                self.put(ch)
            i += 1

    def csi(self, params, final):
        nums = [int(p) if p.isdigit() else 0 for p in params.lstrip("?").split(";")] if params else []
        first = nums[0] if nums else 0
        if final in "Hf":
            self.r = min(self.rows - 1, max(0, (nums[0] if nums and nums[0] else 1) - 1))
            self.c = min(self.cols - 1, max(0, (nums[1] if len(nums) > 1 and nums[1] else 1) - 1))
        elif final == "J":
            rows = range(self.rows) if first == 2 else range(self.r + 1, self.rows)
            for r in rows:
                self.grid[r] = [" "] * self.cols
            if first != 2:
                self.grid[self.r][self.c:] = [" "] * (self.cols - self.c)
        elif final == "K":
            if first == 0:
                self.grid[self.r][self.c:] = [" "] * (self.cols - self.c)
            elif first == 2:
                self.grid[self.r] = [" "] * self.cols
        elif final == "A":
            self.r = max(0, self.r - (first or 1))
        elif final == "B":
            self.r = min(self.rows - 1, self.r + (first or 1))
        elif final == "C":
            self.c = min(self.cols - 1, self.c + (first or 1))
        elif final == "D":
            self.c = max(0, self.c - (first or 1))
        elif final == "G":
            self.c = max(0, (first or 1) - 1)
        elif final == "d":
            self.r = max(0, (first or 1) - 1)
        elif final in "hl" and params in ("?1049", "?47", "?1047"):
            self.grid = [[" "] * self.cols for _ in range(self.rows)]

    def text(self):
        return "\n".join("".join(row).rstrip() for row in self.grid)


class ScreenTerminal(Terminal):
    def __init__(self, args, env=None):
        super().__init__(args, env)
        self.screen = Screen()
        self.resize(self.screen.cols)

    def drain(self, timeout):
        if select.select([self.master], [], [], timeout)[0]:
            data = os.read(self.master, 65536)
            self.output.extend(data)
            self.screen.feed(data)
            del self.output[:-131072]

    def see(self, needle):
        deadline = time.monotonic() + 20
        while needle not in self.screen.text():
            if time.monotonic() >= deadline:
                raise AssertionError(f"Missing {needle!r} on screen:\n{self.screen.text()}")
            self.drain(0.1)


FIXTURE = Path(__file__).resolve().parent / "model_fixture.dart"
DART = os.environ.get("DART", "dart")


class Fixture:
    def __init__(self, log):
        self.log = Path(log)
        self.process = subprocess.Popen([DART, "run", str(FIXTURE), str(self.log)],
                                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        line = self.process.stdout.readline()
        assert line.startswith("PORT "), line
        self.port = int(line.split()[1])

    def url(self, path):
        return f"http://127.0.0.1:{self.port}{path}"

    def requests(self):
        if not self.log.exists():
            return []
        return [json.loads(l) for l in self.log.read_text().splitlines() if l]

    def chats(self):
        return [r for r in self.requests() if r["method"] == "POST"]

    def stop(self):
        if self.process.poll() is None:
            self.process.stdin.close()
            self.process.wait(timeout=10)


def environment(directory):
    env = {k: v for k, v in os.environ.items()
           if not k.endswith("_API_KEY") and not k.startswith("HARNESS_")}
    env.update(HARNESS_LANG="en", GW_TOKEN="gw-key", CORP_TOKEN="corp-key")
    return env


def step(name):
    print(f"PTY models: {name}", flush=True)


def settle(terminal, seconds):
    """Waits while still reading the terminal, so the harness never blocks."""
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        terminal.drain(max(0.0, min(0.05, deadline - time.monotonic())))


def wait_chat(fixture, count, terminal):
    # Keep reading the terminal: a full pty (small on macOS) blocks the
    # harness before it can send the request.
    deadline = time.monotonic() + 20
    while len(fixture.chats()) < count:
        assert time.monotonic() < deadline, (fixture.requests(), terminal.screen.text())
        terminal.drain(0.1)
    return fixture.chats()[count - 1]


def submit(terminal, text):
    """Types a message into the full-screen composer and sends it.

    The composer may still be settling after a picker closes, and a burst
    that ends in Enter can be read as a paste, so type, settle, then send.
    """
    settle(terminal, 0.3)
    type_slowly(terminal, text)
    terminal.see(text)
    settle(terminal, 0.2)
    terminal.send(b"\r")


def type_slowly(terminal, text):
    """Types one key at a time while reading the screen, as a terminal
    emulator would; an unread PTY stalls the UI's output."""
    for ch in text:
        terminal.send(ch.encode())
        deadline = time.monotonic() + 0.05
        while time.monotonic() < deadline:
            terminal.drain(0.01)


def finish(terminal):
    terminal.send(b"/exit\r")
    terminal.expect(b"HARNESS_SMOKE_EXIT_0")
    os.write(terminal.release_fd, b"verified\n")
    assert terminal.process.wait(timeout=15) == 0


def main(executable):
    with tempfile.TemporaryDirectory() as directory:
        fixture = Fixture(Path(directory, "requests.jsonl"))
        work = Path(directory, "work")
        work.mkdir()
        config = Path(directory, "config.json")
        base = [executable, "--workspace", str(work), "--store", directory + "/store",
                "--config", str(config)]
        env = environment(directory)
        try:
            step("A first run: connection, discovered list, model, default")
            terminal = ScreenTerminal(base, env)
            try:
                terminal.expect(b"Choose a connection")
                terminal.expect(b"+ Custom gateway")
                terminal.expect(b"Choose [1]")
                terminal.send(b"5\r")
                terminal.expect(b"Base URL")
                terminal.send(fixture.url("/gw/v1").encode() + b"\r")
                terminal.expect(b"OpenAI Chat  guessed from the URL")
                terminal.expect(b"Choose [1]")
                terminal.send(b"\r")
                terminal.expect(b"Connection name [local]")
                terminal.send(b"gw\r")
                terminal.expect(b"API key variable")
                terminal.send(b"GW_TOKEN\r")
                terminal.expect(b"Fetching models from gw")
                terminal.expect(b"2 models (2 without chat or tool support hidden)")
                terminal.expect(b"acme/coder-large")
                terminal.expect(b"262k")
                terminal.expect(b"Number, search or model ID [1]")
                terminal.send(b"small\r")
                terminal.expect(b"Default model: gw/acme/coder-small")
                terminal.see("Describe a task")
                submit(terminal, "hello")
                chat = wait_chat(fixture, 1, terminal)
                assert chat["path"] == "/gw/v1/chat/completions", chat
                assert chat["body"]["model"] == "acme/coder-small", chat
                assert chat["authorization"] == "Bearer gw-key", chat
                terminal.see("Hello from acme/coder-small via gw")

                step("C daily switching: /model search, Ctrl+P")
                settle(terminal, 0.3)
                type_slowly(terminal, "/model")
                terminal.send(b"\r")
                terminal.see("this conversation is kept")
                type_slowly(terminal, "large")
                terminal.see("filter large")
                terminal.send(b"\r")
                terminal.see("Model: gw/acme/coder-large")
                submit(terminal, "again")
                chat = wait_chat(fixture, 2, terminal)
                assert chat["body"]["model"] == "acme/coder-large", chat
                terminal.see("Hello from acme/coder-large via gw")
                settle(terminal, 0.3)
                terminal.send(b"\x10")  # Ctrl+P: the only favorite so far
                terminal.see("1/1 gw/acme/coder-small")

                step("D gateway without a model list: /connect, typed ID, no paid check")
                type_slowly(terminal, "/connect")
                terminal.send(b"\r")
                terminal.see("Base URL")
                type_slowly(terminal, fixture.url("/nolist/v1"))
                terminal.send(b"\r")
                terminal.see("Protocol")
                settle(terminal, 0.2)
                terminal.send(b"\r")
                terminal.see("Connection name")
                type_slowly(terminal, "corp")
                terminal.send(b"\r")
                terminal.see("API key variable")
                type_slowly(terminal, "CORP_TOKEN")
                terminal.send(b"\r")
                terminal.see("corp does not offer a model list")
                terminal.see("Model IDs")
                type_slowly(terminal, "corp-a")
                terminal.send(b"\r")
                terminal.see("Check this model?")
                settle(terminal, 0.2)
                before = len(fixture.chats())
                terminal.send(b"\r")  # the default is Skip
                terminal.see("Model: corp/corp-a")
                assert len(fixture.chats()) == before, "a check was sent without being chosen"
                submit(terminal, "yo")
                chat = wait_chat(fixture, before + 1, terminal)
                assert chat["path"] == "/nolist/v1/chat/completions", chat
                assert chat["authorization"] == "Bearer corp-key", chat
                terminal.see("Hello from corp-a via nolist")

                step("E custom ID typed into /model")
                settle(terminal, 0.3)
                type_slowly(terminal, "/model")
                terminal.send(b"\r")
                terminal.see("this conversation is kept")
                type_slowly(terminal, "gw/brand-new")
                terminal.see("gw/brand-new (not in the list)")
                terminal.send(b"\r")
                terminal.see("Model: gw/brand-new")
                finish(terminal)
            finally:
                terminal.close()
            saved = json.loads(config.read_text())
            assert saved["connections"]["corp"]["discovery"] == "off", saved
            assert saved["connections"]["corp"]["models"] == ["corp-a"], saved
            assert "gw-key" not in config.read_text() and "corp-key" not in config.read_text()
            cache = Path(directory, "store", "models-cache.json").read_text()
            assert "gw-key" not in cache and "corp-key" not in cache
            for r in fixture.requests():
                expected = "Bearer corp-key" if r["path"].startswith("/nolist") else "Bearer gw-key"
                assert r["authorization"] == expected, r

            step("D offline: the cached list stays usable")
            fixture.stop()
            terminal = ScreenTerminal(base, env)
            try:
                terminal.see("Describe a task")
                settle(terminal, 0.3)
                type_slowly(terminal, "/model")
                terminal.send(b"\r")
                terminal.see("this conversation is kept")
                terminal.send(b"\x12")  # Ctrl+R
                terminal.see("offline")
                terminal.see("acme/coder-large")
                terminal.send(b"\x1b")
                settle(terminal, 0.3)
                finish(terminal)
            finally:
                terminal.close()

            step("F a schema 1 profile keeps working and the file is left alone")
            fixture = Fixture(Path(directory, "requests-2.jsonl"))
            legacy = Path(directory, "legacy.json")
            original = json.dumps({
                "schemaVersion": 1,
                "defaultProfile": "work",
                "profiles": {"work": {"provider": "openai", "model": "acme/coder-large",
                                      "apiKeyEnv": "GW_TOKEN", "baseUrl": fixture.url("/gw/v1")}},
            }, indent=2)
            legacy.write_text(original)
            terminal = ScreenTerminal([executable, "--workspace", str(work), "--store", directory + "/legacy-store",
                                 "--config", str(legacy)], env)
            try:
                terminal.see("Describe a task")
                submit(terminal, "hello")
                chat = wait_chat(fixture, 1, terminal)
                assert chat["body"]["model"] == "acme/coder-large" and chat["authorization"] == "Bearer gw-key", chat
                terminal.see("Hello from acme/coder-large via gw")
                finish(terminal)
            finally:
                terminal.close()
            assert legacy.read_text() == original
        finally:
            fixture.stop()
    print("PTY models: all scenarios passed", flush=True)


if __name__ == "__main__":
    main(sys.argv[1])
