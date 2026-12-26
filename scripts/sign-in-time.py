#!/usr/bin/env python3
"""Times passkey sign-ins on a computer where Linux Hello is installed (LinuxHello/linux-hello#210).

    make sign-in-time HARDWARE=yes [ROUNDS=10]      in a terminal inside the Plasma session

The budget is 700 ms from a website's request to the signature, on a hardware TPM, without the time
the person takes. The test VM can only measure a software TPM, so the person runs this on a real
computer. It asks the virtual security key for a passkey for example.org and then signs in with it
ROUNDS times. Each time the Linux Hello window opens: type the PIN and press Enter.

Two parts are timed, and their sum is compared with the budget:
  request to window   from the request until KWin, the desktop's window manager, shows the window
  Enter to answer     from the Enter key until the verified signature

What it does to the computer: it loads a small KWin script that reports new windows, and unloads it at
the end. It asks for sudo once, to read the time of the Enter key: the kernel is told to pass on
Enter and nothing else, so the PIN never reaches this program. It leaves the passkey for example.org
behind; delete it under Passkeys in System Settings. A refused round ends the run at once, because a
wrong PIN counts towards the TPM's lockout. Exits 1 if a round fails or the median is over budget.

Needs python3-fido2 and python3-gi, both from the Ubuntu archive.
"""
import os
import statistics
import subprocess
import sys
import tempfile
import threading
import time
import warnings

BUDGET_MS = 700
KEY_NAME = "Linux Hello"  # how the virtual key names itself; a real security key is left alone
BUS_NAME = "io.github.LinuxHello.SignInTime"
SCRIPT_NAME = "linuxhello-sign-in-time"

# Runs as root: prints the time of every press of Enter, on any keyboard. EVIOCSMASK makes the kernel
# drop every other key and every other kind of event before this program can read it.
WATCH_ENTER = r'''
import ctypes, fcntl, glob, select, struct, sys
EVIOCSMASK, EV_SYN, EV_KEY, ENTERS = 0x40104593, 0, 1, (28, 96)
def only(file, kind, codes, size):
    bits = bytearray(size)
    for code in codes: bits[code // 8] |= 1 << code % 8
    held = (ctypes.c_char * size).from_buffer(bits)
    fcntl.ioctl(file, EVIOCSMASK, struct.pack("IIQ", kind, size, ctypes.addressof(held)))
files = []
for path in glob.glob("/dev/input/event*"):
    file = open(path, "rb", buffering=0)
    only(file, EV_KEY, ENTERS, 96)
    only(file, EV_SYN, (EV_KEY,), 8)  # the kernel takes whole 8-byte words
    files.append(file)
if not files: sys.exit("no keyboard")
print("ready", flush=True)
while True:
    for file in select.select(files, [], [])[0]:
        for sec, usec, kind, code, value in struct.iter_unpack("qqHHi", file.read(24 * 64)):
            if kind == EV_KEY and code not in ENTERS: sys.exit("the kernel passed on another key")
            if kind == EV_KEY and value == 1: print(sec + usec / 1e6, flush=True)
'''

# KWin 6 calls the signal windowAdded, KWin 5 clientAdded.
KWIN_SCRIPT = f'''
(workspace.windowAdded || workspace.clientAdded).connect(function (window) {{
    callDBus("{BUS_NAME}", "/", "{BUS_NAME}", "Shown", String(window.resourceClass));
}});
'''
INTERFACE = f'<node><interface name="{BUS_NAME}"><method name="Shown"><arg type="s" direction="in"/></method></interface></node>'


def judge(rounds, budget):
    """The lines to print for `rounds` of (request, shown, enter, answer) times, and whether the
    median of the sums is within `budget` milliseconds."""
    shown = [(s - r) * 1000 for r, s, _, _ in rounds]
    signed = [(a - e) * 1000 for _, _, e, a in rounds]
    sums = [a + b for a, b in zip(shown, signed)]
    lines = [f"{name}: median {statistics.median(v):.0f} ms, {min(v):.0f} to {max(v):.0f} ms, {len(v)} sign-ins"
             for name, v in (("request to window", shown), ("Enter to answer", signed), ("together", sums))]
    within = statistics.median(sums) <= budget
    lines.append(f"{'within' if within else 'OVER'} the budget of {budget:.0f} ms")
    return lines, within


def place(request, windows, enters, answer):
    """The times of one round, or why it cannot be counted: the first window after the request, and
    the last Enter between that and the answer."""
    shown = [t for t in windows if request < t < answer]
    if not shown:
        return None, "no window was seen"
    pressed = [t for t in enters if shown[0] < t < answer]
    if not pressed:
        return None, "it was answered without the Enter key; use the PIN, not a finger or your face"
    return (request, shown[0], pressed[-1], answer), None


def main(rounds, budget):
    from fido2.cose import CoseKey
    from fido2.ctap import CtapError
    from fido2.ctap2 import Ctap2
    from fido2.ctap2.base import Info
    from fido2.hid import CtapHidDevice
    from gi.repository import Gio, GLib

    # python3-fido2 1.1.2, on Ubuntu 24.04, wants a list of extensions, which CTAP lets a key leave out.
    parse = Info.from_dict.__func__
    Info.from_dict = classmethod(lambda cls, data: parse(cls, {2: [], **data}))
    keys = [d for d in CtapHidDevice.list_devices() if KEY_NAME in (d.product_name or "")]
    if not keys:
        sys.exit("Linux Hello's virtual security key is not there: is Linux Hello installed and the session unlocked?")
    key = Ctap2(keys[0])
    if not key.info.options.get("uv"):
        sys.exit("Linux Hello has no PIN yet: set one in System Settings first")

    windows, enters = [], []
    bus = Gio.bus_get_sync(Gio.BusType.SESSION)

    def called(_bus, _sender, _path, _interface, _method, _arguments, invocation):
        windows.append(time.time())
        invocation.return_value(None)

    warnings.simplefilter("ignore", DeprecationWarning)  # its successor is missing on Ubuntu 24.04
    bus.register_object("/", Gio.DBusNodeInfo.new_for_xml(INTERFACE).interfaces[0], called, None, None)
    Gio.bus_own_name_on_connection(bus, BUS_NAME, Gio.BusNameOwnerFlags.NONE, None, None)
    threading.Thread(target=GLib.MainLoop().run, daemon=True).start()

    def scripting(method, arguments=None):
        return bus.call_sync("org.kde.KWin", "/Scripting", "org.kde.kwin.Scripting", method, arguments,
                             None, Gio.DBusCallFlags.NONE, 5000, None)

    print("sudo is needed to read the time of the Enter key, and of no other key.", flush=True)
    if subprocess.run(["sudo", "-v"]).returncode:
        sys.exit("no sudo, so the Enter key cannot be timed")
    watcher = subprocess.Popen(["sudo", "python3", "-c", WATCH_ENTER], stdout=subprocess.PIPE, stdin=subprocess.DEVNULL, text=True)
    if watcher.stdout.readline().strip() != "ready":
        sys.exit("the Enter key cannot be watched")
    threading.Thread(target=lambda: [enters.append(float(line)) for line in watcher.stdout], daemon=True).start()

    times = []
    with tempfile.NamedTemporaryFile("w", suffix=".js") as script:
        script.write(KWIN_SCRIPT)
        script.flush()
        scripting("unloadScript", GLib.Variant("(s)", (SCRIPT_NAME,)))
        scripting("loadScript", GLib.Variant("(ss)", (script.name, SCRIPT_NAME)))
        scripting("start")
        try:
            print("Making a passkey for example.org: type your PIN in the window and press Enter.", flush=True)
            made = key.make_credential(os.urandom(32), {"id": "example.org", "name": "example.org"},
                                       {"id": b"sign-in-time", "name": "timing test"},
                                       [{"type": "public-key", "alg": -7}], options={"uv": True})
            data = made.auth_data.credential_data
            public = CoseKey.parse(dict(data.public_key))
            for number in range(1, rounds + 1):
                time.sleep(1.5)  # the last window closes
                print(f"Sign-in {number} of {rounds}: type your PIN and press Enter.", flush=True)
                digest = os.urandom(32)
                request = time.time()
                got = key.get_assertion("example.org", digest, [{"type": "public-key", "id": data.credential_id}], options={"uv": True})
                answer = time.time()
                got.verify(digest, public)  # raises when the signature is wrong
                if not got.auth_data.is_user_verified():
                    sys.exit("signed without checking the person")
                time.sleep(0.3)  # the reports of the window and of Enter arrive
                one, why = place(request, windows, enters, answer)
                if one is None:
                    sys.exit(f"sign-in {number} cannot be counted: {why}")
                times.append(one)
                print(f"  window {(one[1] - one[0]) * 1000:.0f} ms, signature {(one[3] - one[2]) * 1000:.0f} ms", flush=True)
        except CtapError as error:
            sys.exit(f"refused ({hex(int(error.code))}); stopping, because a wrong PIN counts towards the lockout")
        finally:
            scripting("unloadScript", GLib.Variant("(s)", (SCRIPT_NAME,)))
            subprocess.run(["sudo", "-n", "kill", str(watcher.pid)], stderr=subprocess.DEVNULL)  # sudo passes it on
    lines, within = judge(times, budget)
    print("\n".join(lines))
    print("Delete the passkey for example.org under Passkeys in System Settings.")
    return 0 if within else 1


if __name__ == "__main__":
    if os.environ.get("HARDWARE") != "yes":
        sys.exit("This makes a passkey in this computer's TPM and signs with it. Run it with HARDWARE=yes to agree.")
    count = int(os.environ.get("ROUNDS") or 10)
    if count < 1:
        sys.exit("ROUNDS must be at least 1")
    sys.exit(main(count, float(os.environ.get("BUDGET_MS") or BUDGET_MS)))
