"""Model configuration acceptance in a real terminal, in the order the
design describes: first setup against a gateway inside the full-screen UI,
daily switching, a gateway without a model list, custom IDs on this or
another connection, checking several models of a new connection into the
favorites, reverse cycling, offline use of the cached list, and a schema 1
configuration that keeps working after its upgrade.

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
import termios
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
        return [r for r in self.requests()
                if r["method"] == "POST" and r["path"].endswith("chat/completions")]

    def stop(self):
        if self.process.poll() is None:
            self.process.stdin.close()
            self.process.wait(timeout=10)


def environment(directory):
    env = {k: v for k, v in os.environ.items()
           if not k.endswith("_API_KEY") and not k.startswith("HARNESS_")}
    env.update(HARNESS_LANG="en", GW_TOKEN="gw-key", CORP_TOKEN="corp-key",
               CORP_TOKEN2="corp-key", SHAPED_TOKEN=SHAPED, ACME_AUTH=ACME)
    return env


def see_row(terminal, *parts):
    """Waits for one screen line holding every part."""
    deadline = time.monotonic() + 20
    while not any(all(p in line for p in parts) for line in terminal.screen.text().splitlines()):
        if time.monotonic() >= deadline:
            raise AssertionError(f"No line with {parts!r}:\n{terminal.screen.text()}")
        terminal.drain(0.1)


def press(terminal, key, times=1):
    for _ in range(times):
        terminal.send(key)
        settle(terminal, 0.1)


UP, DOWN, RIGHT, HOME = b"\x1b[A", b"\x1b[B", b"\x1b[C", b"\x1b[H"
CTRL_H = b"\x1b[104;5u"  # kitty keyboard; the legacy byte 0x08 is Backspace


PASTED = "sk-paste-synthetic-4444555566667777"  # synthetic, never a real key
SHAPED = "SYNTHETIC_SHAPED_KEY_1234"  # synthetic, registered as SHAPED_TOKEN
# Synthetic, in a custom variable with no _TOKEN-like suffix that no
# connection uses yet, so nothing registers it as a secret in advance.
ACME = "ACMESYNTHETICAUTHVALUE42"


def assert_hidden(terminal):
    """The pasted key is neither painted nor written raw to the terminal."""
    raw = bytes(terminal.output)
    assert PASTED.encode() not in raw, "the pasted key reached the terminal output"
    assert b"[DEBUG]" not in raw, "debug output reached the terminal"
    assert PASTED not in terminal.screen.text(), "the pasted key is on screen"


class LineTerminal(Terminal):
    """A plain terminal that also keeps everything the process wrote."""

    def __init__(self, args, env=None):
        super().__init__(args, env)
        self.everything = bytearray()

    def drain(self, timeout):
        if select.select([self.master], [], [], timeout)[0]:
            data = os.read(self.master, 65536)
            self.output.extend(data)
            self.everything.extend(data)
            del self.output[:-131072]

    def echo_on(self):
        return bool(termios.tcgetattr(self.slave)[3] & termios.ECHO)

    def canonical(self):
        return bool(termios.tcgetattr(self.slave)[3] & termios.ICANON)


def init_in_line_mode(executable, directory, work, fixture, env):
    """harness init, the line-mode entry: a key pasted at the variable-name
    prompt the moment it appears is not echoed; echo is back afterwards,
    after Ctrl+C too; piped input keeps working (see the CI smoke step)."""
    config = Path(directory, "init.json")
    args = [executable, "init", "--workspace", str(work), "--store", directory + "/init-store",
            "--config", str(config)]
    terminal = LineTerminal(args, env)
    try:
        assert terminal.echo_on()
        terminal.expect(b"Choose [")
        terminal.send(b":custom\r")
        terminal.expect(b"Base URL")
        terminal.send(fixture.url("/gw/v1").encode() + b"\r")
        terminal.expect(b"Choose [1]")  # protocol, guessed
        terminal.send(b"\r")
        terminal.expect(b"Connection name")
        # The name and, on the next line, the key arrive in one paste,
        # before the variable-name prompt exists.
        terminal.send(b"gw\r" + PASTED.encode() + b"\r")
        terminal.expect(b"API key variable")
        terminal.expect(b"looks like a key")
        terminal.expect(b"API key variable")
        terminal.expect(b": ")
        # Pasted as soon as the prompt is on screen.
        terminal.send(PASTED.encode() + b"\r")
        terminal.expect(b"looks like a key")
        terminal.expect(b"API key variable")
        terminal.expect(b": ")
        # A registered key that is shaped like a variable name.
        terminal.send(SHAPED.encode() + b"\r")
        terminal.expect(b"looks like a key")
        terminal.expect(b"API key variable")
        terminal.expect(b": ")
        terminal.send(b"GW_TOKEN\r")
        terminal.expect(b"Number, search or model ID")
        terminal.send(b"1\r")
        terminal.expect(b"HARNESS_SMOKE_EXIT_0")
        assert terminal.echo_on(), "echo was not restored"
        assert terminal.canonical(), "line editing was not restored"
        assert PASTED.encode() not in terminal.everything, "the pasted key was echoed"
        assert SHAPED.encode() not in terminal.everything, "the registered key was echoed"
        assert b"gw\r\n" in terminal.everything or b"gw\n" in terminal.everything, "the name was not shown"
        os.write(terminal.release_fd, b"verified\n")
        assert terminal.process.wait(timeout=15) == 0
    finally:
        terminal.close()
    saved = config.read_text()
    assert '"apiKeyEnv":"GW_TOKEN"' in saved.replace(" ", "") and PASTED not in saved
    assert SHAPED not in saved

    # Ctrl+C at the hidden prompt cancels and gives the echo back.
    config.unlink()
    terminal = LineTerminal(args, env)
    try:
        terminal.expect(b"Choose [")
        terminal.send(b":custom\r")
        terminal.expect(b"Base URL")
        terminal.send(fixture.url("/gw/v1").encode() + b"\r")
        terminal.expect(b"Choose [1]")
        terminal.send(b"\r")
        terminal.expect(b"Connection name")
        terminal.send(b"gw\r")
        terminal.expect(b"API key variable")
        terminal.expect(b": ")
        terminal.send(PASTED[:12].encode())
        settle(terminal, 0.3)
        assert not terminal.echo_on(), "echo is on at the variable-name prompt"
        terminal.send(b"\x03")
        terminal.expect(b"HARNESS_SMOKE_EXIT_")
        assert terminal.echo_on(), "echo was not restored after Ctrl+C"
        assert terminal.canonical(), "line editing was not restored after Ctrl+C"
        assert PASTED[:12].encode() not in terminal.everything
        os.write(terminal.release_fd, b"verified\n")
        terminal.process.wait(timeout=15)
    finally:
        terminal.close()
    assert not config.exists() or PASTED not in config.read_text()


def plain_connect(executable, directory, work, fixture, env):
    """/connect in the plain REPL: a name and a key pasted together, then an
    unregistered key shaped like a variable name, typed key by key; then
    the variable's own name is saved. Nothing of either key is echoed and
    the terminal is back to normal line editing afterwards."""
    root = Path(directory, "plain-connect")
    (root / "work").mkdir(parents=True)
    config = root / "config.json"
    terminal = LineTerminal([executable, "--plain", "--workspace", str(root / "work"),
                             "--store", str(root / "store"), "--config", str(config),
                             "--model", "scripted:test"], env)
    try:
        terminal.expect(b"you> ")
        terminal.send(b"/connect\r")
        terminal.expect(b"Base URL")
        terminal.send(fixture.url("/old/v1").encode() + b"\r")
        terminal.expect(b"Choose [1]")
        terminal.send(b"\r")
        terminal.expect(b"Connection name")
        terminal.send(b"acme\r" + PASTED.encode() + b"\r")
        terminal.expect(b"looks like a key")
        terminal.expect(b"API key variable")
        terminal.expect(b": ")
        for ch in ACME:
            terminal.send(ch.encode())
            settle(terminal, 0.02)
        settle(terminal, 0.2)
        assert not terminal.echo_on(), "echo is on at the variable-name prompt"
        terminal.send(b"\r")
        terminal.expect(b"looks like a key")
        terminal.expect(b"API key variable")
        terminal.expect(b": ")
        terminal.send(b"ACME_AUTH\r")
        terminal.expect(b"Number, search or model ID")
        terminal.send(b"1\r")
        terminal.expect(b"Active model: acme/")
        terminal.expect(b"you> ")
        assert terminal.echo_on() and terminal.canonical(), "the terminal was not restored"
        terminal.send(b"/exit\r")
        terminal.expect(b"HARNESS_SMOKE_EXIT_0")
        assert terminal.echo_on() and terminal.canonical()
        for secret in (PASTED, ACME):
            assert secret[:6].encode() not in terminal.everything, "a key was echoed"
        os.write(terminal.release_fd, b"verified\n")
        assert terminal.process.wait(timeout=15) == 0
    finally:
        terminal.close()
    saved = json.loads(config.read_text())
    assert saved["connections"]["acme"]["apiKeyEnv"] == "ACME_AUTH", saved
    assert PASTED not in config.read_text() and ACME not in config.read_text()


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
                # Setup opens inside the full-screen UI.
                terminal.see("Choose a connection")
                terminal.see("+ Custom gateway")
                settle(terminal, 0.3)
                # Rows: "No key found", openai, anthropic, gemini, "Other",
                # local, custom gateway, demo.
                terminal.send(b"7")
                terminal.see("Base URL")
                type_slowly(terminal, fixture.url("/gw/v1"))
                terminal.send(b"\r")
                terminal.see("guessed from the URL")
                settle(terminal, 0.2)
                terminal.send(b"\r")
                terminal.see("Connection name")
                type_slowly(terminal, "gw")
                terminal.send(b"\r")
                terminal.see("API key variable")
                # A key pasted where the variable NAME belongs: masked on
                # screen, never echoed by the input parser, refused.
                settle(terminal, 0.2)
                terminal.send(b"\x1b[200~" + PASTED.encode() + b"\x1b[201~")
                terminal.see("••••••••")
                settle(terminal, 0.3)
                assert_hidden(terminal)
                terminal.send(b"\r")
                terminal.see("looks like a key")
                settle(terminal, 0.3)
                assert_hidden(terminal)
                type_slowly(terminal, "GW_TOKEN")
                terminal.see("••••••••")  # names are masked while typed too
                terminal.send(b"\r")
                terminal.see("2 models (2 without chat or tool support hidden)")
                terminal.see("Choose a model · gw")
                terminal.see("acme/coder-large")
                terminal.see("262k")
                type_slowly(terminal, "small")
                terminal.see("filter small")
                terminal.send(b"\r")
                terminal.see("Default model: gw/acme/coder-small")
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
                terminal.see("gw/acme/coder-small  ★ 1/1")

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

                step("V an explicit check marks the model verified; changing the connection clears it")
                settle(terminal, 0.3)
                type_slowly(terminal, "/model")
                terminal.send(b"\r")
                terminal.see("this conversation is kept")
                # Rows: Favorites, gw/acme/coder-small, corp/corp-a (current),
                # the corp group, the gw group, ...
                see_row(terminal, "corp/corp-a", "unchecked")
                press(terminal, RIGHT)
                terminal.see("source: added by hand · unchecked")
                press(terminal, DOWN, 6)  # to "Check it"
                checks = len(fixture.chats())
                terminal.send(b"\r")
                terminal.see("source: added by hand · verified")
                assert len(fixture.chats()) == checks + 1, fixture.chats()
                terminal.send(b"\x1b")
                terminal.see("this conversation is kept")
                see_row(terminal, "corp/corp-a", "verified")
                press(terminal, DOWN)  # the corp group title
                press(terminal, RIGHT)
                terminal.see("Connection corp")
                terminal.see("Key variable")
                press(terminal, DOWN, 2)
                terminal.send(b"\r")
                terminal.see("API key variable")
                type_slowly(terminal, "CORP_TOKEN2")
                terminal.send(b"\r")
                terminal.see("CORP_TOKEN2")
                settle(terminal, 0.3)
                terminal.send(b"\x1b")
                terminal.see("this conversation is kept")
                see_row(terminal, "corp/corp-a", "unchecked")
                terminal.send(b"\x1b")
                settle(terminal, 0.3)
                saved = json.loads(config.read_text())
                assert saved["connections"]["corp"]["apiKeyEnv"] == "CORP_TOKEN2", saved

                step("E custom ID typed into /model")
                settle(terminal, 0.3)
                type_slowly(terminal, "/model")
                terminal.send(b"\r")
                terminal.see("this conversation is kept")
                type_slowly(terminal, "gw/brand-new")
                terminal.see("brand-new on gw")
                terminal.send(b"\r")
                terminal.see("Model: gw/brand-new")

                step("E an unlisted ID on another connection, chosen from a list")
                settle(terminal, 0.3)
                type_slowly(terminal, "/model")
                terminal.send(b"\r")
                terminal.see("this conversation is kept")
                type_slowly(terminal, "zz-preview")
                terminal.see("zz-preview on gw")
                terminal.see("Use on another connection")
                terminal.send(b"\x1b[B")  # down to "on another connection"
                settle(terminal, 0.2)
                terminal.send(b"\r")
                terminal.see("Use zz-preview on")
                settle(terminal, 0.2)
                # corp is the only other connection with a key.
                terminal.send(b"\r")
                terminal.see("Model: corp/zz-preview")
                sent = len(fixture.chats())
                submit(terminal, "preview")
                chat = wait_chat(fixture, sent + 1, terminal)
                assert chat["path"] == "/nolist/v1/chat/completions", chat
                assert chat["body"]["model"] == "zz-preview", chat
                assert chat["authorization"] == "Bearer corp-key", chat
                terminal.see("Hello from zz-preview via nolist")

                step("B2 a new connection: check several models into the favorites")
                settle(terminal, 0.3)
                type_slowly(terminal, "/connect")
                terminal.send(b"\r")
                terminal.see("Base URL")
                type_slowly(terminal, fixture.url("/gw/v1"))
                terminal.send(b"\r")
                terminal.see("Protocol")
                settle(terminal, 0.2)
                terminal.send(b"\r")
                terminal.see("Connection name")
                type_slowly(terminal, "gw2")
                terminal.send(b"\r")
                terminal.see("API key variable")
                type_slowly(terminal, "GW_TOKEN")
                terminal.send(b"\r")
                terminal.see("Add models from gw2 to favorites")
                terminal.see("▾ Show all 4")
                assert "acme/chat-notools" not in terminal.screen.text()
                # Backspace, in both encodings, edits the search only.
                type_slowly(terminal, "zz")
                terminal.see("filter zz")
                press(terminal, b"\x7f")
                press(terminal, b"\x08")
                settle(terminal, 0.3)
                assert "filter z" not in terminal.screen.text(), terminal.screen.text()
                assert "acme/chat-notools" not in terminal.screen.text(), terminal.screen.text()
                # Ctrl+H, as a terminal reporting modifiers sends it.
                terminal.send(CTRL_H)
                terminal.see("acme/chat-notools")
                see_row(terminal, "text-embedding-3-small", "not a chat model")
                see_row(terminal, "acme/chat-notools", "no tool calls")
                terminal.see("▴ Filter again")
                # The visible row folds the list back.
                terminal.send(b"\r")
                terminal.see("▾ Show all 4")
                settle(terminal, 0.3)
                assert "acme/chat-notools" not in terminal.screen.text(), terminal.screen.text()
                press(terminal, HOME)
                terminal.send(b" ")
                terminal.see("1 checked")
                terminal.send(b"\x1b[B")
                settle(terminal, 0.2)
                terminal.send(b" ")
                terminal.see("2 checked")
                terminal.send(b"\r")
                terminal.see("Added 2 to favorites")
                terminal.see("Model: gw2/acme/coder-large")

                step("C Shift+Ctrl+P cycles the favorites backwards")
                settle(terminal, 0.3)
                terminal.send(b"\x1b[112;6u")  # Shift+Ctrl+P, kitty keyboard
                terminal.see("Shift+Ctrl+P previous")
                finish(terminal)
            finally:
                terminal.close()
            saved = json.loads(config.read_text())
            assert saved["connections"]["corp"]["discovery"] == "off", saved
            assert saved["connections"]["corp"]["models"] == ["corp-a"], saved
            assert saved["favorites"][-2:] == ["gw2/acme/coder-large", "gw2/acme/coder-small"], saved
            assert "corp/zz-preview" in saved["favorites"], saved
            assert saved["connections"]["corp"]["apiKeyEnv"] == "CORP_TOKEN2", saved
            cached = json.loads(Path(directory, "store", "models-cache.json").read_text())
            others = [m["id"] for m in cached["connections"]["gw"]["others"]]
            assert others == ["acme/chat-notools", "text-embedding-3-small"], cached
            # The check was made with CORP_TOKEN; it does not carry over.
            check = cached["verified"]["corp"]
            assert "corp-a" in check["models"] and " CORP_TOKEN " in check["fingerprint"], cached
            assert "gw-key" not in config.read_text() and "corp-key" not in config.read_text()
            assert PASTED not in config.read_text()
            cache = Path(directory, "store", "models-cache.json").read_text()
            assert "gw-key" not in cache and "corp-key" not in cache
            for r in fixture.requests():
                if r["path"].endswith("/api/show"):
                    continue
                expected = "Bearer corp-key" if r["path"].startswith("/nolist") else "Bearer gw-key"
                assert r["authorization"] == expected, r

            step("I harness init in line mode hides a key pasted as the variable name")
            init_in_line_mode(executable, directory, work, fixture, env)

            step("P /connect in the plain REPL hides keys typed or pasted as the variable name")
            plain_connect(executable, directory, work, fixture, env)

            step("D offline: the cached list stays usable; an old cache holding a key is cleaned first")
            fixture.stop()
            cache_file = Path(directory, "store", "models-cache.json")
            old = json.loads(cache_file.read_text())
            # As an older harness could have written it: the gateway echoed
            # the (synthetic) key in a model name.
            old["connections"]["gw"]["models"][0]["name"] = "Large, served for gw-key"
            cache_file.write_text(json.dumps(old, indent=2))
            assert "gw-key" in cache_file.read_text()
            terminal = ScreenTerminal(base, env)
            try:
                terminal.see("Describe a task")
                settle(terminal, 0.3)
                type_slowly(terminal, "/model")
                terminal.send(b"\r")
                terminal.see("this conversation is kept")
                cleaned = cache_file.read_text()
                assert "gw-key" not in cleaned, "the old cache still holds the key"
                assert "Large, served for [redacted]" in cleaned
                assert json.loads(cleaned)["verified"]["corp"]["models"], "safe records were dropped"
                terminal.send(b"\x12")  # Ctrl+R
                terminal.see("offline")
                terminal.see("acme/coder-large")
                terminal.send(b"\x1b")
                settle(terminal, 0.3)
                finish(terminal)
            finally:
                terminal.close()

            step("F a schema 1 profile keeps working; the file is upgraded with a backup")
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
                terminal.see("Upgraded the configuration to schema 2")
                submit(terminal, "hello")
                chat = wait_chat(fixture, 1, terminal)
                assert chat["body"]["model"] == "acme/coder-large" and chat["authorization"] == "Bearer gw-key", chat
                terminal.see("Hello from acme/coder-large via gw")
                finish(terminal)
            finally:
                terminal.close()
            assert Path(directory, "config.v1.json").read_text() == original
            upgraded = json.loads(legacy.read_text())
            assert upgraded["schemaVersion"] == 2 and upgraded["defaultModel"] == "work", upgraded
            assert upgraded["aliases"]["work"]["model"] == "local/acme/coder-large", upgraded
        finally:
            fixture.stop()
    print("PTY models: all scenarios passed", flush=True)


if __name__ == "__main__":
    main(sys.argv[1])
