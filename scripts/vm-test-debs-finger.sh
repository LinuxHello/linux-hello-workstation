#!/usr/bin/env bash
# The checks are strings run by eval, which shellcheck does not read.
# shellcheck disable=SC2016,SC2034
# linux-hello#750 in the desktop VM: a finger answers sudo in a terminal that Plasma's menu started, and does
# not while the person is also signed in over SSH or while the screen is locked. The finger is a virtual
# one: fprintd is the real service with libfprint's virtual device. Prints PASS or FAIL per check.
#
#   export LH_VM_NAME=linux-hello-vm-2604-desktop LH_VM_RELEASE=26.04 LH_VM_SSH_PORT=2224
#   scripts/vm.sh up && scripts/vm-test-debs-finger.sh [DIR]   screenshots go to DIR
#
# Run it directly: `make` points at the VM without a desktop. $LH_TREE and $LH_DEBS are as in
# vm-test-debs-kubuntu.sh. It changes only the VM, and puts back what scripts/vm-desktop.sh made.
set -euo pipefail
source "$(dirname "$0")/../common.sh"
source "$(dirname "$0")/vm-config.sh"
: "${LH_VM_DIR:=$LH_VM_ROOT/${LH_VM_NAME:-linux-hello-vm}}"
vm="$(dirname "$0")/vm.sh"
out="${1:-finger-shots}"
tree="${LH_TREE:-$CLONE_DIR}"
mkdir -p "$out"
r() { bash "$vm" ssh "$@"; }
bash "$vm" status | grep -q '^running' || die "the VM is not running: scripts/vm.sh up"
r 'command -v startplasma-wayland >/dev/null' || die "the VM has no desktop: scripts/vm-desktop.sh"
source "$(dirname "$0")/vm-debs-common.sh"
source "$(dirname "$0")/vm-passkey-common.sh" # keys()
fail=0
check() { if eval "$2" >/dev/null 2>&1; then echo "PASS $1"; else echo "FAIL $1"; fail=$((fail + 1)); fi; }
wait_for() { r "for _ in \$(seq $1); do $2 && exit 0; sleep 0.5; done; exit 1"; }
screen_lock='DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus busctl --user call org.freedesktop.ScreenSaver /ScreenSaver org.freedesktop.ScreenSaver Lock'

if [[ -n "${LH_DEBS:-}" ]]; then r 'rm -rf ~/debs && mkdir ~/debs'; tar -C "$LH_DEBS" -c . | r 'tar -C ~/debs -x'; else debs_into_vm; r 'rm -f ~/debs/linuxhello-greeter_*.deb'; fi
log "a computer like Kubuntu, with a virtual fingerprint reader"
sddm_instead_of_greetd
check "apt_installs_everything" 'r "$apt install -y ~/debs/*.deb fprintd"'
r 'sudo tpm2_dictionarylockout --clear-lockout; sudo tpm2_dictionarylockout --setup-parameters --max-tries=100 --recovery-time=10 --lockout-recovery-time=10' 2>/dev/null || true
r 's=$(ls /usr/share/wayland-sessions | grep -m1 -E "^plasma(wayland)?\.desktop"); sudo mkdir -p /etc/sddm.conf.d; printf "[Autologin]\nUser=lh\nSession=%s\n" "$s" | sudo tee /etc/sddm.conf.d/lh748.conf >/dev/null
# A libfprint of its own, which a VM may have from driver tests, lacks the virtual device.
# The socket goes in a runtime directory of its own: fprintd sees the rest of the system read-only.
sudo install -d /etc/systemd/system/fprintd.service.d
printf "[Service]\nUnsetEnvironment=LD_LIBRARY_PATH\nEnvironment=FP_VIRTUAL_DEVICE=/run/fprint-virtual/dev.sock\nRuntimeDirectory=fprint-virtual\nRuntimeDirectoryPreserve=yes\n" | sudo tee /etc/systemd/system/fprintd.service.d/zz-lh750.conf >/dev/null
cat > /tmp/scan.py; sudo install -m644 /tmp/scan.py /usr/local/share/lh750-scan.py' <<'PY'
# Touches the virtual reader with the finger of that name; the driver listens once a client claims it.
import socket, sys, time
for _ in range(100):
    try:
        s = socket.socket(socket.AF_UNIX); s.connect("/run/fprint-virtual/dev.sock"); break
    except OSError:
        time.sleep(0.1)
else:
    sys.exit(1)
s.sendall(("SCAN %s\n" % sys.argv[1]).encode()); time.sleep(0.3); s.close()
PY
restart 1-login
check "a_person_sets_a_pin" 'r "printf \"246810\n246810\n\" | linuxhello-ctl pin set"'
r 'pkill -x linuxhello-setu' || true
r '(sudo timeout 40 fprintd-enroll lh > /tmp/enroll.out 2>&1 &) ; sleep 2; for _ in 1 2 3 4 5 6 7; do sudo python3 /usr/local/share/lh750-scan.py index || true; sleep 0.7; done; sleep 1; cat /tmp/enroll.out' || true
check "a_finger_is_enrolled" 'r "sudo fprintd-list lh | grep -qi finger"'

# Opens a terminal with sudo through the user's service manager, as Plasma's menu does, and touches the
# reader six seconds later, both from timers, so that no SSH session has to be open. The sudoers rule comes
# last: from then on sudo asks. Enter ends the PIN question, which sudo's terminal cannot do by itself.
sudo_by_finger() { # screenshot name
  r 'sudo rm -f /tmp/lh750; export XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus
  systemd-run --user --quiet --collect --on-active=5 --timer-property=AccuracySec=100ms --unit=lh750 -E WAYLAND_DISPLAY=wayland-0 -E QT_QPA_PLATFORM=wayland konsole --nofork -e sh -c "sudo -k; sudo id -u > /tmp/lh750; sleep 1"
  sudo systemd-run --quiet --collect --on-active=11 --timer-property=AccuracySec=100ms --unit=lh750-scan python3 /usr/local/share/lh750-scan.py index
  echo "lh ALL=(ALL) ALL" | sudo tee /etc/sudoers.d/zz-lh750 >/dev/null'
  sleep 13; bash "$vm" screenshot "$out/$1.png" >/dev/null; keys ret; sleep 3
}
over() { # ends a terminal that still asks, and lets sudo work without a password again
  r 'printf "1357911\n" | sudo -S rm -f /etc/sudoers.d/zz-lh750 >/dev/null 2>&1; XDG_RUNTIME_DIR=/run/user/1000 systemctl --user stop lh750.service lh750.timer 2>/dev/null; sudo systemctl stop lh750-scan.timer lh750-scan.service 2>/dev/null; true'
}
# How often the Agent refused the sensors for that reason since the VM started.
refused() { r "sudo journalctl -b -q --no-pager -o cat LH_EVENT=sensors_refused LH_REASON=$1 | wc -l"; }

log "nobody is signed in over SSH"
sudo_by_finger 2-finger; answer=$(r 'cat /tmp/lh750' || true); over
check "a_finger_answers_sudo_in_a_plasma_terminal" '[ "$answer" = 0 ]'
check "and_no_sensor_was_refused" '[ "$(r "sudo journalctl -b -q --no-pager -o cat LH_EVENT=sensors_refused | wc -l")" = 0 ]'

log "the same while an SSH session is open"
r 'sleep 60' & ssh_session=$!
sleep 2; sudo_by_finger 3-ssh-open; answer=$(r 'cat /tmp/lh750' || true); over
kill "$ssh_session" 2>/dev/null || true; r 'pkill -x sleep' || true
check "it_does_not_while_an_ssh_session_is_open" '[ "$answer" != 0 ] && [ "$(refused remote)" -ge 1 ]'

log "the same behind a locked screen"
sleep 3; r "$screen_lock" >/dev/null; sleep 6
sudo_by_finger 4-locked; answer=$(r 'cat /tmp/lh750' || true); over
check "it_does_not_behind_a_locked_screen" '[ "$answer" != 0 ] && [ "$(refused inactive)" -ge 1 ]'

log "put the VM back"
r 'sudo fprintd-delete lh >/dev/null 2>&1; sudo rm -f /etc/systemd/system/fprintd.service.d/zz-lh750.conf /usr/local/share/lh750-scan.py; sudo systemctl daemon-reload; sudo systemctl stop fprintd' || true
greetd_instead_of_sddm
[[ "$fail" -eq 0 ]] && echo "ALL PASSED" || echo "$fail FAILED"
exit "$fail"
