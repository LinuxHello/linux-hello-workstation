#!/usr/bin/env bash
# The checks are strings run by eval, which shellcheck does not read.
# shellcheck disable=SC2016,SC2034
# linux-hello#748 in the desktop VM: a computer like Kubuntu, one "apt install" and no other command. The
# setup wizard opens at the login and sets a PIN; the lock screen opens with the PIN and with the account
# password, and not with a wrong PIN; sudo takes the PIN; removal puts everything back. Prints PASS or
# FAIL per check.
#
#   export LH_VM_NAME=linux-hello-vm-2604-desktop LH_VM_RELEASE=26.04 LH_VM_SSH_PORT=2224
#   scripts/vm.sh up && scripts/vm-test-debs-kubuntu.sh [DIR]   screenshots go to DIR
#
# Run it directly: `make` points at the VM without a desktop. The packages are built with `make debs` of
# $LH_TREE (default: $CLONE_DIR), or are the ones in $LH_DEBS, a directory, as somebody would get them. It
# changes only the VM, and puts back what scripts/vm-desktop.sh made. SDDM signs lh in by itself here,
# because the login screen is not what this checks.
set -euo pipefail
source "$(dirname "$0")/../common.sh"
source "$(dirname "$0")/vm-config.sh"
: "${LH_VM_DIR:=$LH_VM_ROOT/${LH_VM_NAME:-linux-hello-vm}}"
vm="$(dirname "$0")/vm.sh"
out="${1:-kubuntu-shots}"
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
# The pattern starts at the program's path, so that it does not find the shell that runs pgrep.
greeter='pgrep -u lh -f "^(/usr)?/lib/.*/libexec/kscreenlocker_greet" >/dev/null'
locked() { r "$greeter"; }
lock() {
  r 'DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus busctl --user call org.freedesktop.ScreenSaver /ScreenSaver org.freedesktop.ScreenSaver Lock' >/dev/null
  wait_for 40 "$greeter"; sleep 5
  keys shift; sleep 3 # the first key only shows the field
}
unlocked() { wait_for 20 "! $greeter"; }

if [[ -n "${LH_DEBS:-}" ]]; then r 'rm -rf ~/debs && mkdir ~/debs'; tar -C "$LH_DEBS" -c . | r 'tar -C ~/debs -x'; else debs_into_vm; r 'rm -f ~/debs/linuxhello-greeter_*.deb'; fi
log "a computer like Kubuntu"
sddm_instead_of_greetd
pam_before=$(r 'cat /etc/pam.d/* | sha256sum'); files_before=$(r 'ls /etc/pam.d')
r 'sudo tpm2_dictionarylockout --clear-lockout; sudo tpm2_dictionarylockout --setup-parameters --max-tries=100 --recovery-time=10 --lockout-recovery-time=10' 2>/dev/null || true

log "one apt install"
check "apt_installs_everything" 'r "$apt install -y ~/debs/*.deb"'
said=$(r 'linuxhello-pam status; systemctl is-active linuxhello-agent linuxhello-tpm-provider linuxhello-ctap; cat /etc/X11/default-display-manager' || true); sed 's/^/INFO /' <<<"$said"
check "sudo_and_the_lock_screen_are_on_and_the_console_is_not" 'grep -qE "^sudo +enabled" <<<"$said" && grep -qE "^unlock +enabled" <<<"$said" && grep -qE "^login +disabled" <<<"$said"'
check "the_services_run" '[ "$(grep -cx active <<<"$said")" = 3 ]'
check "sddm_stays_the_login_screen" 'grep -qx /usr/bin/sddm <<<"$said" && ! r "command -v greetd"'

log "the next login"
r 's=$(ls /usr/share/wayland-sessions | grep -m1 -E "^plasma(wayland)?\.desktop"); sudo mkdir -p /etc/sddm.conf.d; printf "[Autologin]\nUser=lh\nSession=%s\n" "$s" | sudo tee /etc/sddm.conf.d/lh748.conf >/dev/null'
restart 1-login
check "the_setup_wizard_opens" 'wait_for 100 "pgrep -u lh -x linuxhello-setu"'
sleep 14; bash "$vm" screenshot "$out/2-wizard.png" >/dev/null
keys ret; sleep 1; keys 2 4 6 8 1 0 ret 2 4 6 8 1 0 ret; sleep 5; bash "$vm" screenshot "$out/3-pin.png" >/dev/null
check "it_sets_the_pin" 'r "sudo test -d /var/lib/linuxhello/users/1000"'
keys ret; sleep 1; keys ret; sleep 2
check "it_ends" '! r "pgrep -u lh -x linuxhello-setu"'

log "the lock screen"
lock; bash "$vm" screenshot "$out/4-locked.png" >/dev/null
check "the_screen_locks" locked
check "the_lock_screen_asks_linux_hello" 'r "grep -q pam_linuxhello.so /etc/pam.d/kde"'
keys 9 9 9 9 9 9 ret; sleep 5; bash "$vm" screenshot "$out/5-wrong-pin.png" >/dev/null
check "a_wrong_pin_does_not_open_it" locked
keys 2 4 6 8 1 0 ret
check "the_pin_opens_it" unlocked
bash "$vm" screenshot "$out/6-unlocked.png" >/dev/null
lock; keys ret; sleep 4; bash "$vm" screenshot "$out/7-password.png" >/dev/null; keys 1 3 5 7 9 1 1 ret
check "enter_and_the_account_password_open_it" unlocked

log "sudo, in a terminal of the session"
# systemd-run starts the terminal under the user's service manager, as Plasma's menu does (linux-hello#749).
# lh may use sudo without a password in the VM; for this check it must not.
r 'echo "lh ALL=(ALL) ALL" | sudo tee /etc/sudoers.d/zz-lh748 >/dev/null
export XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus
systemd-run --user --quiet --collect --unit=lh748 -E WAYLAND_DISPLAY=wayland-0 -E QT_QPA_PLATFORM=wayland konsole --nofork -e sh -c "sudo -k; sudo id -u > /tmp/lh748; sleep 5"'; sleep 6
bash "$vm" screenshot "$out/8-sudo.png" >/dev/null; keys 2 4 6 8 1 0 ret; sleep 4
check "sudo_takes_the_pin" 'r "grep -qx 0 /tmp/lh748"'
r 'printf "1357911\n" | sudo -S rm -f /etc/sudoers.d/zz-lh748 /tmp/lh748' >/dev/null 2>&1 || true
check "the_agent_offers_no_sensor_there" 'r "sudo journalctl -b -q --no-pager -o cat LH_EVENT=sensors_refused LH_REASON=no-seat | grep -q ."'

log "removal"
check "apt_removes_everything" 'r "$apt remove -y linuxhello"'
check "every_sign_in_file_is_as_it_was" '[ "$(r "cat /etc/pam.d/* | sha256sum")" = "$pam_before" ] && [ "$(r "ls /etc/pam.d")" = "$files_before" ]'
lock || true; keys 1 3 5 7 9 1 1 ret
check "the_lock_screen_still_opens_with_the_account_password" unlocked

log "put the VM back"
greetd_instead_of_sddm
[[ "$fail" -eq 0 ]] && echo "ALL PASSED" || echo "$fail FAILED"
exit "$fail"
