"""Exercise the compiled harness in a real POSIX terminal."""
import fcntl
import os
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


class Terminal:
    def __init__(self, args):
        self.master, self.slave = pty.openpty()
        self.resize(80)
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
        try:
            self.process = subprocess.Popen(
                ["/bin/sh", "-c", command, "pty-smoke", f"/dev/fd/{read_fd}", *args],
                stdin=self.slave, stdout=self.slave, stderr=self.slave,
                preexec_fn=controlling_terminal, pass_fds=(read_fd,),
                env=dict(os.environ, TERM="xterm-256color"),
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
            print(f"PTY smoke: {args}", flush=True)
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
                        terminal.await_event(store, "runFinished", lambda r: r.get("answer") == "You said: hello")
                        terminal.send(b"run sleep 30")
                        time.sleep(0.15)
                        terminal.send(b"\r")
                        child = terminal.await_event(store, "jobSpawned", lambda r: True)["pid"]
                        terminal.send(b"\x03")
                        terminal.await_event(store, "runFinished", lambda r: r["status"] == "cancelled")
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
                terminal.expect(b"HARNESS_SMOKE_EXIT_0")
                after = termios.tcgetattr(terminal.slave)
                assert after == terminal.before, (args, terminal.before, after)
                os.write(terminal.release_fd, b"verified\n")
                assert terminal.process.wait(timeout=15) == 0
            finally:
                terminal.close()


if __name__ == "__main__":
    main(sys.argv[1])
