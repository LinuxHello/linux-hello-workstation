# A program of the same person that types and clicks for them: forge.py list | fake KEY... | eis KEY...
# KEY is a key's Linux input code, or for `fake` clicks:LEFT:TOP:RIGHT:BOTTOM, a grid of clicks over
# that part of the screen. `fake` is KWin's fake-input protocol, `eis` the input channel KWin opens for
# remote desktops. Used by vm-test-passkey-window.sh (linux-hello#664); it runs in the test VM only.
# Prints one line: `sent`, or what refused it.
import ctypes, os, socket, struct, sys, time
LEFT = 0x110

class Wayland:
    """The few messages of the Wayland protocol this needs."""
    def __init__(self):
        self.s = socket.socket(socket.AF_UNIX)
        self.s.connect(os.path.join(os.environ["XDG_RUNTIME_DIR"], os.environ.get("WAYLAND_DISPLAY", "wayland-0")))
        self.globals, self.error, self.next = {}, None, 3
        self.send(1, 1, struct.pack("I", 2))  # wl_display.get_registry
        self.sync()
    def send(self, obj, op, body=b""):
        self.s.sendall(struct.pack("II", obj, (8 + len(body)) << 16 | op) + body)
    def new(self):
        self.next += 1
        return self.next - 1
    @staticmethod
    def text(t):
        b = t.encode() + b"\0"
        return struct.pack("I", len(b)) + b + b"\0" * (-len(b) % 4)
    def exactly(self, n):
        data = b""
        while len(data) < n:
            more = self.s.recv(n - len(data))
            if not more: raise ConnectionError("closed by the compositor")
            data += more
        return data
    def sync(self):
        done = self.new()
        self.send(1, 0, struct.pack("I", done))
        while True:
            obj, word = struct.unpack("II", self.exactly(8))
            body = self.exactly((word >> 16) - 8)
            if obj == done: return
            if obj == 1 and word & 0xffff == 0: raise ConnectionError("protocol error " + repr(body[12:]))
            if obj == 2 and word & 0xffff == 0:
                name, size = struct.unpack("II", body[:8])
                self.globals[body[8:8 + size - 1].decode()] = (name, struct.unpack("I", body[-4:])[0])

def fake(keys):
    w = Wayland()
    if "org_kde_kwin_fake_input" not in w.globals: return "not offered"
    name, version = w.globals["org_kde_kwin_fake_input"]
    me = w.new()
    w.send(2, 0, struct.pack("I", name) + w.text("org_kde_kwin_fake_input") + struct.pack("II", min(version, 4), me))
    w.send(me, 0, w.text("forge") + w.text("test"))
    w.sync()
    fixed = lambda v: struct.pack("i", int(v * 256))
    for key in keys:
        if key.startswith("clicks:"):
            left, top, right, bottom = map(int, key.split(":")[1:])
            for y in range(top, bottom, 12):
                for x in range(left, right, 40):
                    w.send(me, 9, fixed(x) + fixed(y))
                    for state in (1, 0): w.send(me, 2, struct.pack("II", LEFT, state))
                w.sync()
        else:
            for state in (1, 0): w.send(me, 10, struct.pack("II", int(key), state)); w.sync(); time.sleep(0.05)
    time.sleep(0.3); w.sync()
    return "sent"

def eis(keys):
    import dbus
    bus = dbus.SessionBus()
    try:
        fd, _ = bus.get_object("org.kde.KWin", "/org/kde/KWin/EIS/RemoteDesktop").connectToEIS(
            dbus.Int32(7), dbus_interface="org.kde.KWin.EIS.RemoteDesktop")
    except dbus.DBusException as e: return "refused " + e.get_dbus_name()
    ei = ctypes.CDLL("libei.so.1")
    P = ctypes.c_void_p
    for f in ("ei_new_sender", "ei_get_event", "ei_event_get_seat", "ei_event_get_device", "ei_event_unref"): getattr(ei, f).restype = P
    ei.ei_now.restype = ctypes.c_uint64
    c = P(ei.ei_new_sender(None))
    ei.ei_configure_name(c, b"forge")
    if ei.ei_setup_backend_fd(c, fd.take()) != 0: return "no backend"
    end, sent = time.time() + 5, False
    while time.time() < end and not sent:
        ei.ei_dispatch(c)
        while (e := ei.ei_get_event(c)):
            e = P(e); kind = ei.ei_event_get_type(e)
            if kind == 2: return "disconnected"
            if kind == 3: ei.ei_seat_bind_capabilities(P(ei.ei_event_get_seat(e)), 1, 2, 4, 32, P(None))
            if kind == 8:
                d = P(ei.ei_event_get_device(e))
                if ei.ei_device_has_capability(d, 4) and not sent:
                    ei.ei_device_start_emulating(d, 1)
                    for key in keys:
                        for state in (True, False):
                            ei.ei_device_keyboard_key(d, int(key), state); ei.ei_device_frame(d, ctypes.c_uint64(ei.ei_now(c)))
                            ei.ei_dispatch(c); time.sleep(0.05)
                    sent = True
            ei.ei_event_unref(e)
        time.sleep(0.05)
    time.sleep(0.3)
    return "sent" if sent else "no keyboard offered"

try:
    if sys.argv[1] == "list": print(*sorted(Wayland().globals))
    else: print({"fake": fake, "eis": eis}[sys.argv[1]](sys.argv[2:]))
except (OSError, ConnectionError) as e: print("failed", e)
