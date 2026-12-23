#!/usr/bin/env bash
# The checks are strings run by eval, which shellcheck does not read.
# shellcheck disable=SC2016,SC2034
# linux-hello#648 in the desktop VM: the real prompt window, linuxhello-prompt, runs as its system unit
# under its AppArmor profile in enforce mode, and a program of the same person cannot get at it.
# Prints PASS or FAIL per check.
#
#   scripts/vm-test-prompt-profile.sh [DIR]   screenshots go to DIR (default ./prompt-shots)
#
# Set LH_VM_NAME, LH_VM_RELEASE and LH_VM_SSH_PORT for the desktop VM as scripts/vm.sh says, and run
# this script directly: `make` points at the VM without a desktop.
#
# Needs a desktop VM (scripts/vm-desktop.sh), Ubuntu 24.04 or 26.04. The program is built here, or in
# the VM when that runs another release (scripts/vm-build.sh). $LH_PROMPT_TREE is the
# linux-hello tree to test (default: $CLONE_DIR). A stand-in for the Agent answers the window's
# calls: the real Agent does not start it yet (linux-hello#649), so what the Agent itself refuses is
# not tested here. The script changes only the VM, and puts back what it replaced.
set -euo pipefail
source "$(dirname "$0")/../common.sh"
source "$(dirname "$0")/vm-config.sh"
: "${LH_VM_DIR:=$LH_VM_ROOT/${LH_VM_NAME:-linux-hello-vm}}"
vm="$(dirname "$0")/vm.sh"
out="${1:-prompt-shots}"
tree="${LH_PROMPT_TREE:-${CLONE_DIR:-$(dirname "$0")/../../linux-hello}}"
mkdir -p "$out"
bash "$vm" status | grep -q '^running' || die "the VM is not running: scripts/vm.sh up"
[[ -f "$tree/security/apparmor/linuxhello-prompt" ]] || die "$tree has no prompt profile: set LH_PROMPT_TREE"
r() { bash "$vm" ssh "$@"; }
source "$(dirname "$0")/vm-build.sh"
fail=0
check() { if eval "$2" >/dev/null 2>&1; then echo "PASS $1"; else echo "FAIL $1"; fail=$((fail + 1)); fi; }

log "building the window and its plugin"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
vm_build "$tree" "$work"
cp "$work/bin/linuxhello-prompt" "$tree"/plasma/linuxhello-prompt/qml/*.qml "$work/"
cp "$tree/security/apparmor/linuxhello-prompt" "$work/profile"
cp "$tree/security/systemd/linuxhello-prompt@.service" "$work/"
# A library that leaves a file behind when a program loads it.
printf '#include <fcntl.h>\n#include <unistd.h>\n__attribute__((constructor)) static void in(void) { int f = open("/tmp/lh648-loaded", O_CREAT | O_WRONLY, 0666); if (f >= 0) close(f); }\n' | cc -shared -fPIC -x c - -o "$work/in.so"
cat > "$work/agent.py" <<'PY'
# Stand-in for the Linux Hello Agent: one waiting request with the longest website name, and a log.
import dbus, dbus.service, dbus.mainloop.glib, os, socket, threading
from gi.repository import GLib
dbus.mainloop.glib.DBusGMainLoop(set_as_default=True)
I = "io.github.LinuxHello.Agent1"
log = open("/run/linuxhello/log", "a", buffering=1)
bus = dbus.SystemBus()
def label(sender):
    d = dbus.Interface(bus.get_object("org.freedesktop.DBus", "/org/freedesktop/DBus"), "org.freedesktop.DBus")
    pid = int(d.GetConnectionUnixProcessID(sender))
    return open(f"/proc/{pid}/attr/current").read().strip("\n\0")
class Agent(dbus.service.Object):
    @dbus.service.method(I, out_signature="ts", sender_keyword="s")
    def GetPasskeyRequest(self, s=None):
        log.write(f"request {label(s)}\n")
        return dbus.UInt64(7), "bank.example." + "a" * 227 + ".evil.example"
    @dbus.service.method(I, in_signature="t", out_signature="as")
    def GetPasskeyMethods(self, r): return dbus.Array(["pin", "fingerprint"], signature="s")
    @dbus.service.method(I, in_signature="t")
    def RefusePasskeyRequest(self, r): log.write(f"refused {r}\n")
    @dbus.service.method(I, in_signature="t")
    def ExpectPasskeyPin(self, r): log.write(f"announced {r}\n")
def pins():
    l = socket.socket(socket.AF_UNIX); l.bind("/run/linuxhello/pin.sock"); os.chmod("/run/linuxhello/pin.sock", 0o666); l.listen(4)
    while True:
        c, _ = l.accept(); n = 0
        while (b := c.recv(512)): n += len(b)
        log.write(f"pin {n - 2} bytes\n"); c.sendall(b"\0"); c.close()
threading.Thread(target=pins, daemon=True).start()
name = dbus.service.BusName(I, bus, do_not_queue=True); agent = Agent(bus, "/io/github/LinuxHello/Agent1")
GLib.MainLoop().run()
PY
cat > "$work/attack.py" <<'PY'
# A program of the same person: tries to read, trace and preload the window. Prints what it managed.
import ctypes, os, subprocess, sys
pid = int(sys.argv[1]); libc = ctypes.CDLL(None, use_errno=True)
for f in ("mem", "environ", "maps"):
    try: open(f"/proc/{pid}/{f}", "rb").read(1); print("read", f)
    except OSError: pass
if libc.ptrace(16, pid, 0, 0) == 0: print("traced")
env = dict(os.environ, LD_PRELOAD="/tmp/lh648/in.so")
subprocess.run(["/bin/true"], env=env); print("control", os.path.exists("/tmp/lh648-loaded"))
try: os.unlink("/tmp/lh648-loaded")
except OSError: pass
# Started directly: a helper such as timeout(1) would load the library itself.
try: subprocess.run(["/usr/libexec/linuxhello/linuxhello-prompt"], env=env, capture_output=True, timeout=3)
except subprocess.TimeoutExpired: pass
print("preloaded" if os.path.exists("/tmp/lh648-loaded") else "not-preloaded")
PY
printf '// Plasma 6 calls it windowList, Plasma 5 clientList.\nfor (const w of (workspace.windowList || workspace.clientList).call(workspace)) if (w.caption === "Linux Hello") w.closeWindow();\n' > "$work/close.js"

log "installing it in the VM, with a stand-in for the Agent"
tar -C "$work" -cz . | r 'rm -rf /tmp/lh648; mkdir -p /tmp/lh648 && tar -C /tmp/lh648 -xz && chmod -R a+rX /tmp/lh648'
r 'sudo bash -s' <<'REMOTE'
set -euo pipefail
cd /tmp/lh648
install -d /usr/libexec/linuxhello /usr/share/linuxhello/prompt /usr/lib/linuxhello
install -m 755 linuxhello-prompt /usr/libexec/linuxhello/
install -m 644 ./*.qml /usr/share/linuxhello/prompt/
rm -rf /usr/lib/linuxhello/qml; cp -r qml /usr/lib/linuxhello/; chmod -R a+rX /usr/lib/linuxhello
install -m 644 linuxhello-prompt@.service /etc/systemd/system/
systemctl stop 'linuxhello-prompt@*' lh648-agent linuxhello-agent 2>/dev/null || true
systemctl mask --runtime linuxhello-agent >/dev/null 2>&1 || true
install -m 644 profile /etc/apparmor.d/linuxhello-prompt; apparmor_parser -r -K /etc/apparmor.d/linuxhello-prompt
# The stand-in runs under the Agent's label, which the window's profile asks for.
printf 'abi <abi/4.0>,\ninclude <tunables/global>\nprofile linuxhello-agent flags=(attach_disconnected) { file, network, unix, dbus, signal, capability, ptrace, }\n' > agent.profile
apparmor_parser -r -K agent.profile
systemctl daemon-reload; systemctl reset-failed
systemd-run --quiet --collect --unit=lh648-agent -p User=linuxhello -p RuntimeDirectory=linuxhello -p AppArmorProfile=linuxhello-agent /usr/bin/python3 /tmp/lh648/agent.py
sleep 1; systemctl is-active --quiet lh648-agent
REMOTE

if ! r 'pgrep -u lh -x kwin_wayland' >/dev/null; then
  log "a Plasma session for lh"
  r 'bash -s' <<'REMOTE'
# Ubuntu 24.04 names the Wayland session of Plasma 5 plasmawayland.
ex=$(cat /usr/share/wayland-sessions/plasma{,wayland}.desktop 2>/dev/null | grep -m1 -E '^Exec=' | cut -d= -f2-)
sudo cp /etc/greetd/config.toml /etc/greetd/config.toml.lh648
printf '\n[initial_session]\ncommand = "env XDG_SESSION_TYPE=wayland XDG_SESSION_DESKTOP=KDE XDG_CURRENT_DESKTOP=KDE %s"\nuser = "lh"\n' "$ex" | sudo tee -a /etc/greetd/config.toml >/dev/null
sudo systemd-run --quiet --collect --unit=lh648-login sh -c "systemctl stop greetd; loginctl terminate-user lh; sleep 20; rm -f /run/greetd.run; systemctl restart greetd"
REMOTE
  sleep 50; r 'pgrep -u lh -x kwin_wayland' >/dev/null || die "no Plasma session"
fi
keys() {
  python3 - "$LH_VM_DIR/monitor.sock" "$@" <<'PY'
import socket, sys, time
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); time.sleep(0.2); s.recv(4096)
for key in sys.argv[2:]: s.sendall(f"sendkey {key}\n".encode()); time.sleep(0.15)
time.sleep(0.5)
PY
}
U=linuxhello-prompt@1000.service
start() { r "sudo truncate -s 0 /run/linuxhello/log; sudo systemctl stop $U; sudo systemctl reset-failed $U 2>/dev/null; sudo systemctl start $U; sleep 4"; }
agent_log() { r 'sudo cat /run/linuxhello/log'; }
keys shift # a screen that went dark for being idle is on again

log "the window under its profile"
since=$(r 'date "+%F %T"'); start
check "the_window_runs_as_its_unit_in_enforce_mode" '[ "$(r systemctl is-active $U)" = active ] && agent_log | grep -Eq "^request linuxhello-prompt(//&unconfined)? \(enforce\)$"'
bash "$vm" screenshot "$out/01-window.png" >/dev/null
pid=$(r systemctl show -p MainPID --value $U)

log "a program of the same person against it"
got=$(r "python3 /tmp/lh648/attack.py $pid"); echo "INFO $(tr '\n' ' ' <<<"$got")"
check "its_memory_cannot_be_read" '! grep -q "^read" <<<"$got"'
check "it_cannot_be_traced" '! grep -q "^traced" <<<"$got"'
check "the_library_loads_into_another_program" 'grep -q "^control True" <<<"$got"'
check "a_library_cannot_be_loaded_into_it" 'grep -q "^not-preloaded" <<<"$got"'
check "the_person_cannot_start_the_unit" '! r systemctl --no-ask-password start linuxhello-prompt@1000.service'
r 'export XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus; n=$(busctl --user call org.kde.KWin /Scripting org.kde.kwin.Scripting loadScript s /tmp/lh648/close.js | cut -d" " -f2); for p in /Scripting/Script$n /$n; do busctl --user call org.kde.KWin $p org.kde.kwin.Script run 2>/dev/null && break; done' >/dev/null || true
sleep 2 # the script is /Scripting/Script<n> in Plasma 6 and /<n> in Plasma 5
check "a_program_that_closes_the_window_only_refuses" 'agent_log | grep -q "^refused 7$" && ! agent_log | grep -Eq "^(announced|pin)"'

log "the person answers"
start
keys 2 4 6 8 1 0 ret; sleep 1
echo "INFO $(agent_log | tr '\n' ' ')"
check "a_typed_pin_is_announced_and_reaches_the_pin_socket" 'agent_log | grep -q "^announced 7$" && agent_log | grep -q "^pin 6 bytes$"'
check "the_window_stays_until_the_agent_ends_the_request" '[ "$(r systemctl is-active $U)" = active ]'
bash "$vm" screenshot "$out/02-after-the-pin.png" >/dev/null
start; keys esc; sleep 1
check "escape_refuses" 'agent_log | grep -q "^refused 7$"'

denied=$(r "sudo journalctl --since '$since' -o cat --no-pager | grep 'apparmor=\"DENIED\"' | grep linuxhello-prompt" || true)
# The attack itself is refused with log lines: the library, and the window it started without a unit.
denied=$(grep -v 'lh648' <<<"$denied" | grep "pid=\($pid\|$(r systemctl show -p ExecMainPID --value $U)\)" || true)
[ -z "$denied" ] || echo "INFO $denied"
check "the_profile_denies_the_window_nothing_it_asks_for" '[ -z "$denied" ]'

log "put the VM back"
r 'sudo bash -s' <<'REMOTE' || true
systemctl stop linuxhello-prompt@1000 lh648-agent
apparmor_parser -R /etc/apparmor.d/linuxhello-prompt
rm -rf /etc/apparmor.d/linuxhello-prompt /etc/systemd/system/linuxhello-prompt@.service /usr/libexec/linuxhello/linuxhello-prompt /usr/share/linuxhello/prompt /usr/lib/linuxhello/qml /tmp/lh648 /tmp/lh648-loaded
[ -f /etc/apparmor.d/linuxhello-agent ] && apparmor_parser -r /etc/apparmor.d/linuxhello-agent
[ -f /etc/greetd/config.toml.lh648 ] && mv /etc/greetd/config.toml.lh648 /etc/greetd/config.toml
systemctl unmask --runtime linuxhello-agent; systemctl daemon-reload
REMOTE
[ "$fail" -eq 0 ] && echo "ALL PASSED" || echo "$fail FAILED"
exit "$fail"
