#!/usr/bin/env python3
"""Times how long a finger takes to open the Plasma lock screen (LinuxHello/linux-hello#208).

    make unlock-time [ROUNDS=5]      in a terminal inside the Plasma session

The budget is one second from the touch to the open session. The test VM has only a virtual finger, so
the person runs this on a computer with a real fingerprint reader, Linux Hello and an enrolled finger.
It locks the screen ROUNDS times. Each time: press Enter, then touch the reader.

Two parts are timed, and their sum is compared with the budget:
  touch to match     from the moment the reader reports a finger until fprintd says that it matches
  match to open      from there until the session is no longer locked

The first moment is when the reader's driver reports the finger, which is a little after the skin
touches it. It cannot be measured closer without a camera. Some drivers never report it: then only the
second part is printed, and nothing is judged.

It changes nothing on the computer. It asks for sudo once, to listen to two services on the system bus:
fprintd and logind. Neither carries a PIN or a fingerprint. Exits 1 when the median is over budget or a
round fails.
"""
import json
import os
import queue
import statistics
import subprocess
import sys
import threading
import time

BUDGET_MS = 1000
WAIT_S = 60  # for one unlock
READER = "net.reactivated.Fprint.Device"
SESSION = "org.freedesktop.login1.Session"
# Ends with this program, however it ends: `read` returns when the pipe closes.
LISTEN = """busctl --system --json=short monitor \
 --match="type='signal',path_namespace='/net/reactivated/Fprint'" \
 --match="type='signal',path_namespace='/org/freedesktop/login1/session',member='PropertiesChanged'" &
read -r _; kill $!"""


def event(line):
    """(time, what) for a line of the monitor that matters here, else None. `what` is touch, match,
    no-match, locked or open."""
    try:
        message = json.loads(line)
        data = message["payload"]["data"]
        when = message["timestamp-realtime"] / 1e6
        if message["interface"] == READER and message["member"] == "VerifyStatus":
            return {"verify-match": (when, "match"), "verify-no-match": (when, "no-match")}.get(data[0])
        if message["member"] != "PropertiesChanged":
            return None
        if data[0] == READER and data[1].get("finger-present", {}).get("data") is True:
            return when, "touch"
        if data[0] == SESSION and "LockedHint" in data[1]:
            return when, "locked" if data[1]["LockedHint"]["data"] else "open"
    except (ValueError, KeyError, TypeError, IndexError):
        pass
    return None


def place(events):
    """(touch or None, match, open) of one unlock, or why it cannot be counted: the last match before the
    session opened, and the last touch before that match."""
    opened = next((t for t, what in events if what == "open"), None)
    if opened is None:
        return None, "the screen did not open"
    matches = [t for t, what in events if what == "match" and t <= opened]
    if not matches:
        return None, "it was opened without a finger"
    touches = [t for t, what in events if what == "touch" and t <= matches[-1]]
    return (touches[-1] if touches else None, matches[-1], opened), None


def judge(rounds, budget):
    """The lines to print, and whether the median is within `budget` milliseconds; None when the
    reader did not report every touch."""
    parts = [("match to open", [(o - m) * 1000 for _, m, o in rounds])]
    whole = all(t is not None for t, _, _ in rounds)
    if whole:
        parts.insert(0, ("touch to match", [(m - t) * 1000 for t, m, _ in rounds]))
        parts.append(("together", [(o - t) * 1000 for t, _, o in rounds]))
    lines = [f"{name}: median {statistics.median(v):.0f} ms, {min(v):.0f} to {max(v):.0f} ms, {len(v)} unlocks"
             for name, v in parts]
    if not whole:
        lines.append("not judged: this reader does not report when a finger touches it")
        return lines, None
    within = statistics.median(parts[-1][1]) <= budget
    lines.append(f"{'within' if within else 'OVER'} the budget of {budget:.0f} ms")
    return lines, within


def main(rounds, budget):
    print("sudo is needed to hear when the reader sees a finger and when the screen opens.", flush=True)
    if subprocess.run(["sudo", "-v"]).returncode:
        sys.exit("no sudo, so nothing can be timed")
    listener = subprocess.Popen(["sudo", "sh", "-c", LISTEN], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                stderr=subprocess.DEVNULL, text=True)
    heard = queue.Queue()

    def listen():
        for line in listener.stdout:
            one = event(line)
            if one:
                heard.put(one)
        heard.put((time.time(), "gone"))

    threading.Thread(target=listen, daemon=True).start()
    time.sleep(1)
    times = []
    for number in range(1, rounds + 1):
        print(f"Unlock {number} of {rounds}: the screen locks in 3 seconds. Press Enter, then touch the reader.", flush=True)
        time.sleep(3)
        while not heard.empty():
            if heard.get()[1] == "gone":
                sys.exit("the system bus cannot be listened to")
        subprocess.run(["busctl", "--user", "call", "org.freedesktop.ScreenSaver", "/ScreenSaver",
                        "org.freedesktop.ScreenSaver", "Lock"], check=True, stdout=subprocess.DEVNULL)
        events, end = [], time.time() + WAIT_S
        while not events or events[-1][1] != "open":
            try:
                events.append(heard.get(timeout=max(0.0, end - time.time())))
            except queue.Empty:
                break
            if events[-1][1] == "gone":
                sys.exit("the system bus cannot be listened to")
        one, why = place(events)
        if one is None:
            sys.exit(f"unlock {number} cannot be counted: {why}")
        times.append(one)
        touch, match, opened = one
        print(f"  {'touch not reported' if touch is None else f'match {(match - touch) * 1000:.0f} ms'}, "
              f"open {(opened - match) * 1000:.0f} ms", flush=True)
    lines, within = judge(times, budget)
    print("\n".join(lines))
    return 1 if within is False else 0


if __name__ == "__main__":
    count = int(os.environ.get("ROUNDS") or 5)
    if count < 1:
        sys.exit("ROUNDS must be at least 1")
    sys.exit(main(count, float(os.environ.get("BUDGET_MS") or BUDGET_MS)))
