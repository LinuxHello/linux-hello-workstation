#!/usr/bin/env bash
# The checks are strings run by eval, which shellcheck does not read; $apt comes from vm-debs-common.sh.
# shellcheck disable=SC2016,SC2034,SC2154
# linux-hello#755 in the desktop VM: the Plasma lock screen with a PIN and a finger, in the ways people use
# it. It wakes with Enter, the PIN is typed after an empty Enter, the finger comes before or after Enter, a
# wrong PIN is typed first, the screen woke minutes ago. The finger is a virtual one: fprintd is the
# real service with libfprint's virtual device. Prints PASS or FAIL per check.
#
#   export LH_VM_NAME=linux-hello-vm-2604-desktop LH_VM_RELEASE=26.04 LH_VM_SSH_PORT=2224
#   scripts/vm.sh up && scripts/vm-test-debs-lock.sh [DIR]   screenshots go to DIR
#
# Run it directly: `make` points at the VM without a desktop. $LH_TREE and $LH_DEBS are as in
# vm-test-debs-kubuntu.sh. It changes only the VM, and puts back what scripts/vm-desktop.sh made.
set -euo pipefail
source "$(dirname "$0")/../common.sh"
source "$(dirname "$0")/vm-config.sh"
: "${LH_VM_DIR:=$LH_VM_ROOT/${LH_VM_NAME:-linux-hello-vm}}"
vm="$(dirname "$0")/vm.sh"
out="${1:-lock-shots}"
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
# With a second word it also reports the touch itself, as the drivers of real readers do.
import socket, sys, time
def send(command, pause):
    for _ in range(100):
        try:
            s = socket.socket(socket.AF_UNIX); s.connect("/run/fprint-virtual/dev.sock"); break
        except OSError:
            time.sleep(0.1)
    else:
        sys.exit(1)
    s.sendall((command + "\n").encode()); time.sleep(pause); s.close()
if len(sys.argv) > 2: send("FINGER 1", 0.05)
send("SCAN " + sys.argv[1], 0.3)
PY
restart 1-login
check "a_person_sets_a_pin" 'r "printf \"246810\n246810\n\" | linuxhello-ctl pin set"'
r 'pkill -x linuxhello-setu' || true
r '(sudo timeout 40 fprintd-enroll lh > /tmp/enroll.out 2>&1 &) ; sleep 2; for _ in 1 2 3 4 5 6 7; do sudo python3 /usr/local/share/lh750-scan.py index || true; sleep 0.7; done; sleep 1; cat /tmp/enroll.out' || true
check "a_finger_is_enrolled" 'r "sudo fprintd-list lh | grep -qi finger"'

# The pattern starts at the program's path, so that it does not find the shell that runs pgrep.
greeter='pgrep -u lh -f "^(/usr)?/lib/.*/libexec/kscreenlocker_greet" >/dev/null'
locked() { r "$greeter"; }
opens() { wait_for 10 "! $greeter"; } # within 5 seconds
lock() { r "$screen_lock" >/dev/null; wait_for 40 "$greeter"; sleep 4; }
# A reader that nobody listens to is no reason to stop: the check that follows fails then.
touch_reader() { r "sudo timeout 5 python3 /usr/local/share/lh750-scan.py index ${1:-}" || true; }
pin() { keys 2 4 6 8 1 0 ret; }
# Opens the screen for the next check when the last one left it locked, without a word in its result.
next_one() { locked || return 0; sleep 34; keys shift; pin; opens || { keys 1 3 5 7 9 1 1 ret; opens; } || r 'pkill -f libexec/kscreenlocker_greet' || true; }

log "the lock screen"
lock; keys shift; sleep 2; pin
check "the_pin_opens_it" opens
next_one; lock; keys ret; sleep 2; pin
check "the_pin_opens_it_when_enter_woke_the_screen" opens
next_one; lock; keys shift; sleep 2; keys ret; sleep 4; pin
check "the_pin_opens_it_after_an_empty_enter" opens
next_one; lock; keys shift; sleep 2; keys ret; sleep 1; pin; sleep 5
# KDE drops what is typed while no question is open; the PIN has to work at the next try.
if locked; then echo "INFO a PIN typed within the three seconds is lost"; pin; fi
check "a_pin_typed_within_the_three_seconds_opens_it_at_the_next_try" opens
next_one; lock; keys shift; sleep 2; touch_reader; sleep 1; keys ret
check "a_finger_and_then_enter_open_it" opens
next_one; lock; keys shift; sleep 2; keys ret; sleep 1; touch_reader
check "enter_and_then_a_finger_open_it" opens
next_one; lock; keys shift; sleep 2; keys ret; sleep 4; touch_reader; sleep 1; keys ret
check "a_finger_at_the_second_question_opens_it" opens
next_one; lock; keys shift; sleep 2; keys 9 9 9 9 9 9 ret; sleep 1; bash "$vm" screenshot "$out/2-wrong-pin.png" >/dev/null
check "a_wrong_pin_does_not_open_it" locked
sleep 4; pin
check "the_right_pin_opens_it_after_a_wrong_one" opens
next_one; lock; keys shift; sleep 2; keys ret; sleep 4; keys ret; sleep 2; keys 1 3 5 7 9 1 1 ret
check "two_empty_enters_and_the_account_password_open_it" opens

log "a reader that goes away while the question is open (linux-hello#767)"
# The virtual reader reports libfprint's error 257 (FP_DEVICE_ERROR_TOO_HOT) under the question, what a real
# reader does that has listened for minutes. The first check asks KDE's PAM service in a terminal, where the
# module's lines can be read; the second uses the lock screen.
too_hot='sudo timeout 5 python3 -c "import socket; s = socket.socket(socket.AF_UNIX); s.connect(\"/run/fprint-virtual/dev.sock\"); s.sendall(b\"ERROR 257\")"'
next_one
r "$apt install -y -q pamtester >/dev/null 2>&1; cat > /tmp/reader-away.py" <<'PY'
# Prints everything the PAM service kde says, while the reader gets too hot under the first question.
import os, pty, select, subprocess, sys, time
pid, fd = pty.fork()
if pid == 0:
    os.execvp("pamtester", ["pamtester", "kde", "lh", "authenticate"])
said = ""
def until(text, seconds):
    global said
    end, start = time.time() + seconds, len(said)
    while text not in said[start:]:
        if time.time() > end or not select.select([fd], [], [], max(0, end - time.time()))[0]:
            sys.exit("no %r in:\n%s" % (text, said))
        try:
            said += os.read(fd, 4096).decode()
        except OSError:
            sys.exit("ended before %r in:\n%s" % (text, said))
until("touch the fingerprint sensor", 15)
time.sleep(2)  # the reader is claimed and listens
subprocess.run(sys.argv[1], shell=True, check=True)
time.sleep(2)
os.write(fd, b"\n")
until("PIN: ", 15)
os.write(fd, b"246810\n")
until("successfully authenticated", 15)
print(said.replace("\r", ""))
PY
r "timeout 60 python3 /tmp/reader-away.py '$too_hot'" > "$out/reader-away.txt" 2>&1 || true
sed 's/^/INFO /' "$out/reader-away.txt"
check "a_reader_that_goes_away_is_said_once" '[[ "$(grep -c "The fingerprint sensor is not available now. Use your PIN." "$out/reader-away.txt")" == 1 ]]'
check "the_pin_is_taken_after_that" 'grep -q "successfully authenticated" "$out/reader-away.txt"'
lock; keys shift; sleep 2; r "$too_hot" || true; sleep 2; keys ret; sleep 2
bash "$vm" screenshot "$out/3-reader-away.png" >/dev/null; pin
check "the_pin_opens_it_when_the_reader_went_away" opens

log "how long a finger takes (linux-hello#208)"
# The program that a person runs on a real computer; this script presses Enter and touches the reader.
# It comes before the long waits: libfprint switches a reader off that has listened for minutes, to cool down.
next_one
r 'cat > /tmp/unlock-time.py' < "$(dirname "$0")/unlock-time.py"
while IFS= read -r line; do
  echo "INFO $line"
  case "$line" in *"touch the reader."*) sleep 9; keys shift </dev/null; sleep 2; keys ret </dev/null; sleep 1; touch_reader reported </dev/null ;; esac
done < <(r 'export XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus; ROUNDS=3 python3 -u /tmp/unlock-time.py 2>&1; echo exit $?' </dev/null) > "$out/unlock-time.txt"
cat "$out/unlock-time.txt"
check "three_unlocks_with_a_finger_are_timed_within_a_second" 'grep -q "together: .* 3 unlocks" "$out/unlock-time.txt" && grep -qx "INFO exit 0" "$out/unlock-time.txt"'
check "nothing_listens_to_the_bus_afterwards" '! r "pgrep -f \"[b]usctl --system --json\""'

log "a screen that woke long ago (linux-hello#758)"
# The Agent ends an attempt after 60 seconds, and the PAM module used to end after 120.
# By then the display may be off: one key wakes it and the next one shows the field.
woke_long_ago() { next_one; lock; keys shift; sleep "$1"; keys shift; sleep 2; keys shift; sleep 1; }
woke_long_ago 70; pin
check "the_first_pin_opens_it_after_a_minute" opens
woke_long_ago 130; pin
check "the_first_pin_opens_it_after_two_minutes" opens
woke_long_ago 70; keys ret; sleep 1; touch_reader
check "enter_and_then_a_finger_open_it_after_a_minute" opens
woke_long_ago 70; keys 9 9 9 9 9 9 ret; sleep 2
check "a_wrong_pin_does_not_open_it_after_a_minute" locked
sleep 4; pin
check "the_right_pin_opens_it_after_that" opens
woke_long_ago 70; keys ret; sleep 4; keys ret; sleep 2; keys 1 3 5 7 9 1 1 ret
check "two_empty_enters_and_the_account_password_open_it_after_a_minute" opens
next_one
[[ "$fail" -eq 0 ]] || r 'sudo journalctl -b --no-pager -o short-precise -t linuxhello-agent | grep -v GetDefault | cut -c8-170 | tail -n 90'

log "put the VM back"
r 'sudo fprintd-delete lh >/dev/null 2>&1; sudo rm -f /etc/systemd/system/fprintd.service.d/zz-lh750.conf /usr/local/share/lh750-scan.py; sudo systemctl daemon-reload; sudo systemctl stop fprintd' || true
greetd_instead_of_sddm
[[ "$fail" -eq 0 ]] && echo "ALL PASSED" || echo "$fail FAILED"
exit "$fail"
