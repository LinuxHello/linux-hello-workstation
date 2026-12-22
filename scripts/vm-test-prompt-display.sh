#!/usr/bin/env bash
# The checks are strings run by eval, which shellcheck does not read.
# shellcheck disable=SC2016,SC2034
# Spike linux-hello#616 in the desktop VM: can a real Qt Quick window that runs as the system unit
# linuxhello-prompt@<uid>.service reach the user's Plasma session, with PrivateNetwork=yes, and
# which unit setting ends it when the session ends? Prints PASS or FAIL per check, and INFO lines
# with what was observed.
#
#   scripts/vm-test-prompt-display.sh [DIR]   screenshots go to DIR (default ./prompt-shots)
#
# Needs the desktop VM (scripts/vm-desktop.sh). The unit linux-hello ships is read from $CLONE_DIR
# (a main checkout) or $LH_PROMPT_UNIT. It changes only the VM: a unit template, two files
# under /usr/local/libexec/linuxhello and, while it runs, greetd's configuration. It ends the
# desktop session of the user lh.
set -euo pipefail
source "$(dirname "$0")/../common.sh"
source "$(dirname "$0")/vm-config.sh"
: "${LH_VM_DIR:=$LH_VM_ROOT/${LH_VM_NAME:-linux-hello-vm}}"
vm="$(dirname "$0")/vm.sh"
out="${1:-prompt-shots}"
unit_file="${LH_PROMPT_UNIT:-${CLONE_DIR:-$(dirname "$0")/../../linux-hello}/security/systemd/linuxhello-prompt@.service}"
mkdir -p "$out"
bash "$vm" status | grep -q '^running' || die "the VM is not running: scripts/vm.sh up"

log "a fresh Plasma session for lh, and the prompt stand-in with its unit"
bash "$vm" ssh 'bash -s' <<'REMOTE'
set -euo pipefail
sudo install -d /usr/local/libexec/linuxhello
sudo tee /usr/local/libexec/linuxhello/lh-prompt-window.qml >/dev/null <<'QML'
import QtQuick
import QtQuick.Window
Window {
    visible: true; width: 640; height: 240; color: "#203040"; title: "Linux Hello prompt (spike)"
    Text { anchors.centerIn: parent; color: "white"; font.pixelSize: 28; text: "Sign in to example.org?" }
}
QML
sudo tee /usr/local/libexec/linuxhello/lh-prompt-window.py >/dev/null <<'PY'
import os, sys
from PySide6.QtCore import QTimer
from PySide6.QtGui import QGuiApplication
from PySide6.QtQml import QQmlApplicationEngine
app = QGuiApplication(sys.argv)
engine = QQmlApplicationEngine()
engine.load("/usr/local/libexec/linuxhello/lh-prompt-window.qml")
if not engine.rootObjects():
    sys.exit("no window")
shown = []
def frame():
    if not shown:
        shown.append(1)
        print(f"shown platform={app.platformName()} display={os.environ.get('WAYLAND_DISPLAY', '(unset)')} screen={app.primaryScreen().name() or '(none)'}", flush=True)
engine.rootObjects()[0].frameSwapped.connect(frame)
QTimer.singleShot(int(os.environ.get("LH_SECONDS", "20")) * 1000, app.quit)
app.exec()
PY
sudo cp /etc/greetd/config.toml /etc/greetd/config.toml.lh-spike-616
ex=$(grep -E '^Exec=' /usr/share/wayland-sessions/plasma.desktop | cut -d= -f2-)
sudo tee -a /etc/greetd/config.toml >/dev/null <<TOML

[initial_session]
command = "env XDG_SESSION_TYPE=wayland XDG_SESSION_DESKTOP=KDE XDG_CURRENT_DESKTOP=KDE $ex"
user = "lh"
TOML
REMOTE
# KWin must start in a user manager that has no earlier session of lh: one left over names a session
# that is gone, and KWin then starts without any output. So end every session of lh first, from a
# system unit (this ssh login is one of them). greetd runs initial_session once per start.
for try in 1 2 3; do
  bash "$vm" ssh 'sudo systemctl reset-failed lh-spike-616-login.service 2>/dev/null; sudo systemd-run --quiet --collect --unit=lh-spike-616-login sh -c "systemctl stop greetd; loginctl terminate-user lh; sleep 20; rm -f /run/greetd.run; systemctl restart greetd"' || true
  sleep 60
  bash "$vm" ssh 'pgrep -u lh -x kwin_wayland' >/dev/null && break
  echo "no Plasma session after greetd start $try"
done
bash "$vm" ssh 'pgrep -u lh -x kwin_wayland' >/dev/null || die "no Plasma session"

# Writes the unit template with the given [Unit] and [Service] extra lines (\n separated).
unit() {
  bash "$vm" ssh "printf '[Unit]\nDescription=Linux Hello prompt spike for user %%%%i\n$1\n[Service]\nUser=%%i\nEnvironment=XDG_RUNTIME_DIR=/run/user/%%i\nEnvironment=QT_QPA_PLATFORM=wayland\nNoNewPrivileges=yes\n$2\nExecStart=/usr/bin/python3 /usr/local/libexec/linuxhello/lh-prompt-window.py\n' | sudo tee /etc/systemd/system/linuxhello-prompt@.service >/dev/null && sudo systemctl daemon-reload"
}
r() { bash "$vm" ssh "$@"; }
U='linuxhello-prompt@1000.service'
fail=0
check() { if eval "$2" >/dev/null 2>&1; then echo "PASS $1"; else echo "FAIL $1"; fail=$((fail + 1)); fi; }
# Starts the unit, waits, and returns what this run of it logged.
run() {
  wake
  local since; since=$(r 'date "+%F %T"'); r "sudo systemctl reset-failed $U 2>/dev/null; sudo systemctl start $U"; sleep 8
  r "sudo journalctl -u $U --since '$since' --no-pager -o cat"
}
# Presses Shift on the VM's keyboard, so a screen that went dark for being idle is on again.
wake() {
  python3 - "$LH_VM_DIR/monitor.sock" <<'PY'
import socket, sys, time
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); time.sleep(0.2); s.recv(4096)
s.sendall(b"sendkey shift\n"); time.sleep(1)
PY
}
stop() { r "sudo systemctl stop $U"; sleep 1; }
active() { r "systemctl is-active $1" 2>/dev/null || true; }

log "what logind and the user's service manager know about the display"
echo "INFO logind: $(r 'for s in $(loginctl list-sessions --no-legend | awk "\$3 == \"lh\" {print \$1}"); do loginctl show-session $s -p Type -p Display -p Seat | tr "\n" " "; echo; done')"
echo "INFO user manager: $(r 'XDG_RUNTIME_DIR=/run/user/1000 systemctl --user show-environment 2>&1 | grep -E "WAYLAND|DISPLAY|Failed" | tr "\n" " "')"
echo "INFO sockets: $(r 'ls /run/user/1000 | grep "^wayland" | tr "\n" " "')"

log "PrivateNetwork=yes, WAYLAND_DISPLAY not set"
unit "" "PrivateNetwork=yes"
l=$(run); echo "INFO $l"
bash "$vm" screenshot "$out/01-private-network.png" >/dev/null
check "a_qt_window_in_the_system_unit_with_a_private_network_draws_in_the_session" 'grep -q "shown platform=wayland .*screen=[^(]" <<<"$l"'
check "the_unit_has_its_own_network_namespace" '[ "$(r "sudo readlink /proc/\$(systemctl show -p MainPID --value $U)/ns/net")" != "$(r "sudo readlink /proc/1/ns/net")" ]'
stop

log "a display name that does not exist"
unit "" "PrivateNetwork=yes\nEnvironment=WAYLAND_DISPLAY=wayland-9"
l=$(run); echo "INFO $(tr '\n' ' ' <<<"$l" | head -c 400)"
check "with_a_wrong_display_name_no_window_is_drawn" '! grep -q "shown platform" <<<"$l"'
stop

# The unit that linux-hello ships, with only the program swapped for the stand-in (its profile does
# not exist yet, so the profile check and AppArmorProfile= are taken out). $1 is "stripped" to drop
# the unit's two session variables; $2 is the drop-in's extra [Service] lines.
shipped() {
  if [ "$1" = stripped ]; then grep -vE '^Environment=(XDG_RUNTIME_DIR|QT_QPA_PLATFORM)=' "$unit_file"; else cat "$unit_file"; fi |
    bash "$vm" ssh "sudo tee /etc/systemd/system/linuxhello-prompt@.service >/dev/null"
  r "sudo install -d /etc/systemd/system/linuxhello-prompt@.service.d && printf '[Service]\nExecStartPre=\nAppArmorProfile=\nExecStart=\nExecStart=/usr/bin/python3 /usr/local/libexec/linuxhello/lh-prompt-window.py\n$2\n' | sudo tee /etc/systemd/system/linuxhello-prompt@.service.d/spike.conf >/dev/null && sudo systemctl daemon-reload"
}
if [[ -f "$unit_file" ]]; then
  log "the shipped unit, with its hardening"
  vars='Environment=XDG_RUNTIME_DIR=/run/user/%%i'
  stop
  shipped stripped ""
  l=$(run); echo "INFO without the two variables: $(tr '\n' ' ' <<<"$l" | head -c 500)"
  check "the_shipped_unit_without_a_runtime_directory_variable_draws_no_window" '! grep -q "shown platform" <<<"$l"'
  stop
  shipped stripped "$vars"
  l=$(run); echo "INFO with XDG_RUNTIME_DIR only: $(tr '\n' ' ' <<<"$l" | head -c 500)"
  stop
  # A unit that already sets both is run exactly as shipped; an older one gets them added.
  if grep -q '^Environment=QT_QPA_PLATFORM=' "$unit_file"; then
    shipped as-is ""
  else
    shipped as-is "$vars\\nEnvironment=QT_QPA_PLATFORM=wayland"
  fi
  l=$(run); echo "INFO with both variables: $(tr '\n' ' ' <<<"$l" | head -c 500)"
  bash "$vm" screenshot "$out/02-shipped-unit.png" >/dev/null
  check "the_shipped_unit_with_those_two_variables_draws_a_window" 'grep -q "shown platform=wayland .*screen=[^(]" <<<"$l"'
  stop
  r "sudo rm -rf /etc/systemd/system/linuxhello-prompt@.service.d"
else
  log "no linuxhello-prompt@.service at $unit_file: the shipped unit is not tested (set LH_PROMPT_UNIT)"
fi

log "ending with the session: BindsTo and Requisite on the user's runtime directory"
dep='BindsTo=user-runtime-dir@%%i.service\nAfter=user-runtime-dir@%%i.service'
for variant in binds requisite; do
  if [ "$variant" = requisite ]; then dep='Requisite=user-runtime-dir@%%i.service\nPartOf=user-runtime-dir@%%i.service\nAfter=user-runtime-dir@%%i.service'; fi
  unit "$dep" "PrivateNetwork=yes\nEnvironment=LH_SECONDS=600"
  # A user with no session and no lingering: does starting the prompt create a runtime directory?
  r 'id lhn >/dev/null 2>&1 || sudo useradd -m -s /usr/sbin/nologin lhn'
  n=$(r 'id -u lhn')
  r "sudo systemctl start linuxhello-prompt@$n.service" >/dev/null 2>&1 || true
  sleep 3
  echo "INFO $variant, user without a session: prompt=$(active "linuxhello-prompt@$n.service") runtime-dir=$(active "user-runtime-dir@$n.service")"
  if [ "$variant" = requisite ]; then
    check "requisite_does_not_create_a_runtime_directory_for_a_user_without_a_session" '[ "$(active user-runtime-dir@$n.service)" != active ]'
  fi
  r "sudo systemctl stop linuxhello-prompt@$n.service user-runtime-dir@$n.service" >/dev/null 2>&1 || true
done

# Ends every session of lh from a system unit (the ssh logins of this script are sessions of lh
# too), and writes what is still active afterwards.
logout_state() {
  r 'sudo systemctl reset-failed lh-spike-616-logout.service 2>/dev/null; sudo rm -f /run/lh-spike-616.state' >/dev/null || true
  r 'sudo systemd-run --quiet --collect --unit=lh-spike-616-logout sh -c "systemctl stop greetd; loginctl terminate-user lh; sleep 25; { systemctl is-active linuxhello-prompt@1000.service; systemctl is-active user-runtime-dir@1000.service; } > /run/lh-spike-616.state"' >/dev/null || true
  sleep 45
  r 'sudo cat /run/lh-spike-616.state | tr "\n" " "'
}

log "log out while the window runs with no dependency: does it end by itself with its compositor?"
stop
unit "" "PrivateNetwork=yes\nEnvironment=LH_SECONDS=600"
l=$(run); echo "INFO $(grep shown <<<"$l")"
state=$(logout_state)
echo "INFO window, no dependency, after logout (prompt, runtime dir): $state"

log "the same with a program that does not need the display, without and with the dependency"
for variant in none requisite; do
  stop
  d=""; [ "$variant" = requisite ] && d="$dep"
  unit "$d" "ExecStartPre=\nPrivateNetwork=yes"
  r "sudo sed -i 's|^ExecStart=.*|ExecStart=/usr/bin/sleep 600|' /etc/systemd/system/linuxhello-prompt@.service && sudo systemctl daemon-reload && sudo systemctl reset-failed; sudo systemctl start $U"
  echo "INFO sleep, $variant, before logout: $(active $U)"
  state=$(logout_state)
  echo "INFO sleep, $variant, after logout (prompt, runtime dir): $state"
  if [ "$variant" = requisite ]; then
    check "with_requisite_and_partof_the_unit_ends_with_the_users_last_session" '[ "${state%% *}" != active ]'
  else
    check "without_a_dependency_a_unit_outlives_the_users_last_session" '[ "${state%% *}" = active ]'
  fi
  r "sudo systemctl stop $U"
done

log "put the VM back"
r "sudo systemctl stop $U 2>/dev/null; sudo rm -f /etc/systemd/system/linuxhello-prompt@.service /usr/local/libexec/linuxhello/lh-prompt-window.* /run/lh-spike-616.state; sudo userdel -r lhn 2>/dev/null; sudo mv /etc/greetd/config.toml.lh-spike-616 /etc/greetd/config.toml; sudo systemctl daemon-reload" || true
[ "$fail" -eq 0 ] && echo "ALL PASSED" || echo "$fail FAILED"
exit "$fail"
