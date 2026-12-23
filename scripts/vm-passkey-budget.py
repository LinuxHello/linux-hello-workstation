#!/usr/bin/env python3
"""Times passkey sign-ins in the desktop VM (LinuxHello/linux-hello#210). Called by vm-test-passkey-window.sh.

    vm-passkey-budget.py ROUNDS LIMIT_MS        run in the VM's directory, where monitor.sock is

A sign-in has two parts that the computer is answerable for: from the client's request to the first
picture of the window, and from the Enter key to the verified answer. What lies between them is the
person's time and is not counted. The client and the Enter key are timed by the VM's clock; the
picture is seen from outside, through QEMU's monitor, and its time is moved to the VM's clock.
Exits 1 if a round fails or the median of the sums is above LIMIT_MS (0: no limit).
"""
import os
import pathlib
import socket
import statistics
import subprocess
import sys
import tempfile
import time

rounds, limit = int(sys.argv[1]), float(sys.argv[2])
# Neither is an argument, so nobody can name another command or socket.
ssh = ["bash", str(pathlib.Path(__file__).resolve().with_name("vm.sh")), "ssh"]
MONITOR = "monitor.sock"

# Runs in the VM as root: prints the time of every press of Enter, on any keyboard.
WATCH_ENTER = r'''
import glob, select, struct
files = [open(p, "rb", buffering=0) for p in glob.glob("/dev/input/event*")]
print("ready", flush=True)
while True:
    for f in select.select(files, [], [])[0]:
        data = f.read(24 * 64)
        for sec, usec, kind, code, value in struct.iter_unpack("qqHHi", data):
            if (kind, code, value) == (1, 28, 1):
                print(sec + usec / 1e6, flush=True)
'''
# Runs in the VM: answers each line with the VM's time.
CLOCK = "import sys, time\nfor _ in sys.stdin: print(time.time(), flush=True)"


def remote(program, sudo=False):
    command = ("sudo " if sudo else "") + "python3 -c '" + program.replace("'", "'\\''") + "'"
    return subprocess.Popen([*ssh, command], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)


class Monitor:
    def __init__(self):
        self.socket = socket.socket(socket.AF_UNIX)
        self.socket.settimeout(10)
        self.socket.connect(MONITOR)
        self.until_prompt()

    def until_prompt(self):
        seen = b""
        while not seen.endswith(b"(qemu) "):
            seen += self.socket.recv(4096)

    def run(self, command):
        self.socket.sendall(command.encode() + b"\n")
        self.until_prompt()

    def middle(self, path):
        """The middle of the screen, where the window opens, without the clock and the panel."""
        self.run(f"screendump {path}")
        with open(path, "rb") as file:
            assert file.readline().strip() == b"P6"
            width, height = map(int, file.readline().split())
            file.readline()
            pixels = file.read()
        row = width * 3
        return b"".join(pixels[y * row + (width // 2 - 100) * 3: y * row + (width // 2 + 100) * 3]
                        for y in range(height // 2 - 60, height // 2 + 60, 4))


def clock_offset(clock):
    """What to add to this machine's time to get the VM's, from the quickest of 30 exchanges."""
    best = None
    for _ in range(30):
        before = time.time()
        clock.stdin.write("\n")
        clock.stdin.flush()
        there = float(clock.stdout.readline())
        after = time.time()
        if best is None or after - before < best[0]:
            best = (after - before, there - (before + after) / 2)
    return best[1], best[0]


monitor = Monitor()
enter, clock = remote(WATCH_ENTER, sudo=True), remote(CLOCK)
assert enter.stdout.readline().strip() == "ready"
failed, shown, signed = 0, [], []
with tempfile.TemporaryDirectory() as folder:
    picture = os.path.join(folder, "screen.ppm")
    for number in range(1, rounds + 1):
        offset, spread = clock_offset(clock)
        empty = monitor.middle(picture)
        client = subprocess.Popen([*ssh, "python3 /tmp/lh649/client.py time"], stdout=subprocess.PIPE, text=True)
        deadline, seen = time.time() + 15, None
        while seen is None and time.time() < deadline:
            before = time.time()
            if monitor.middle(picture) != empty:
                seen = before + offset
        time.sleep(1)  # the person reads the window
        for key in "2 4 6 8 1 0 ret".split():
            monitor.run(f"sendkey {key}")
            time.sleep(0.15)
        words = client.communicate(timeout=130)[0].split()
        if seen is None or words[:2] != ["signed", "uv"]:
            print(f"round {number}: window {'seen' if seen else 'not seen'}, answer: {' '.join(words)}")
            failed += 1
            break  # the next round would start with a wrong picture or a missing Enter
        pressed = float(enter.stdout.readline())
        start, end = float(words[2]), float(words[3])
        shown.append((seen - start) * 1000)
        signed.append((end - pressed) * 1000)
        print(f"round {number}: window {shown[-1]:.0f} ms, signature {signed[-1]:.0f} ms (clocks agree within {spread * 500:.1f} ms)")
        if not start < seen < pressed < end:
            print(f"round {number}: the times are out of order")
            failed += 1
        time.sleep(1)  # the window closes
for process in (enter, clock):
    process.kill()
if failed or not shown:
    sys.exit(1)
sums = [a + b for a, b in zip(shown, signed)]
for name, values in (("request to window", shown), ("Enter to answer", signed), ("together", sums)):
    print(f"{name}: median {statistics.median(values):.0f} ms, {min(values):.0f} to {max(values):.0f} ms, {len(values)} sign-ins")
if limit and statistics.median(sums) > limit:
    print(f"above the limit of {limit:.0f} ms")
    sys.exit(1)
