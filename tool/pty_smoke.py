"""Exercise the compiled harness in a real POSIX terminal."""
import fcntl
import os
from pathlib import Path
import pty
import json
import select
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import termios
import time


def controlling_terminal():
    os.setsid()
    fcntl.ioctl(0, termios.TIOCSCTTY, 0)


def foreground():
    os.setpgrp()
    signal.signal(signal.SIGTTOU, signal.SIG_IGN)
    os.tcsetpgrp(0, os.getpgrp())
    signal.signal(signal.SIGTTOU, signal.SIG_DFL)


def supervise(control_fd, command):
    # Keep the session leader alive after harness exits. Darwin revokes a
    # controlling terminal on leader exit, even while the parent owns its fd.
    with socket.socket(fileno=control_fd) as control:
        result = subprocess.run(command, preexec_fn=foreground)
        control.sendall(struct.pack("i", result.returncode))
        control.recv(1)


def await_event(store, kind, predicate):
    deadline = time.monotonic() + 20
    while time.monotonic() < deadline:
        for journal in store.glob("*/events.jsonl"):
            for line in journal.read_bytes().split(b"\n")[:-1]:
                row = json.loads(line)
                if row["type"] == kind and predicate(row):
                    return row
        time.sleep(0.05)
    raise AssertionError(f"Missing journal event {kind}")


class Terminal:
    def __init__(self, args):
        self.master, self.slave = pty.openpty()
        self.resize(80)
        self.before = termios.tcgetattr(self.slave)
        self.output = bytearray()
        self.control, peer = socket.socketpair()
        self.control.settimeout(20)
        with peer:
            self.process = subprocess.Popen(
                [sys.executable, __file__, "--supervise", str(peer.fileno()), *args],
                stdin=self.slave, stdout=self.slave, stderr=self.slave,
                preexec_fn=controlling_terminal, pass_fds=(peer.fileno(),),
                env=dict(os.environ, TERM="xterm-256color"),
            )

    def resize(self, columns):
        fcntl.ioctl(self.slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, columns, 0, 0))

    def send(self, data):
        os.write(self.master, data)

    def expect(self, needle):
        deadline = time.monotonic() + 20
        while needle not in self.output:
            if time.monotonic() >= deadline:
                raise AssertionError(f"Missing {needle!r} in {self.output[-2000:]!r}")
            if select.select([self.master], [], [], 0.1)[0]:
                self.output.extend(os.read(self.master, 65536))
        end = self.output.index(needle) + len(needle)
        del self.output[:end]

    def close(self):
        self.control.close()
        if self.process.poll() is None:
            self.process.kill()
        self.process.wait()
        os.close(self.master)
        os.close(self.slave)


def main(executable):
    with tempfile.TemporaryDirectory() as directory:
        work = Path(directory, "work")
        work.mkdir()
        base = [executable, "--workspace", str(work), "--store", directory + "/store",
                "--config", directory + "/config.json"]
        for args, interactive in [
            (["init"], False),
            (["--model", "scripted", "--plain"], False),
            (["--model", "scripted"], True),
        ]:
            terminal = Terminal(base + args + (["--store", directory + "/interactive", "--tier", "yolo"] if interactive else []))
            try:
                if args == ["init"]:
                    for prompt, reply in [(b"Choose provider", b"1"), (b"Model", b"test-model"),
                                          (b"API key environment variable", b"HARNESS_SMOKE_KEY"),
                                          (b"Base URL", b""), (b"Stream responses", b""),
                                          (b"Default permission tier", b""), (b"Profile name", b"test"),
                                          (b"default profile", b"y")]:
                        terminal.expect(prompt)
                        terminal.send(reply + b"\r")
                    terminal.expect(b'Saved profile "test".')
                if "--model" in args:
                    terminal.expect(b"Ready" if interactive else b"you> ")
                    terminal.send(b"hello")
                    time.sleep(0.15)
                    terminal.send(b"\r")
                    if interactive:
                        store = Path(directory, "interactive")
                        await_event(store, "runFinished", lambda r: r.get("answer") == "You said: hello")
                        terminal.send(b"run sleep 30")
                        time.sleep(0.15)
                        terminal.send(b"\r")
                        child = await_event(store, "jobSpawned", lambda r: True)["pid"]
                        terminal.send(b"\x03")
                        await_event(store, "runFinished", lambda r: r["status"] == "cancelled")
                        try:
                            os.kill(child, 0)
                        except ProcessLookupError:
                            pass
                        else:
                            raise AssertionError("Cancelled command survived")
                    else:
                        terminal.expect(b"You said: hello")
                    if interactive:
                        terminal.resize(56)
                        time.sleep(0.1)
                    terminal.send(b"/exit")
                    time.sleep(0.15)
                    terminal.send(b"\r")
                    if interactive:
                        terminal.expect(b"\x1b[?1049l")
                        terminal.expect(b"Resume with: harness --resume")
                status = terminal.control.recv(struct.calcsize("i"), socket.MSG_WAITALL)
                assert struct.unpack("i", status) == (0,), (args, status)
                after = termios.tcgetattr(terminal.slave)
                assert after == terminal.before, (args, terminal.before, after)
                terminal.control.sendall(b"1")
                assert terminal.process.wait(timeout=15) == 0
            finally:
                terminal.close()


if __name__ == "__main__":
    if sys.argv[1] == "--supervise":
        supervise(int(sys.argv[2]), sys.argv[3:])
    else:
        main(sys.argv[1])
